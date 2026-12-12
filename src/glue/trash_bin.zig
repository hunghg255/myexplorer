//! The Recycle Bin view's data (VeloFiles' TrashView.tsx): the bin's items
//! loaded by a job whenever `shared.trash_version` moves while a window
//! shows `trash://`, and the commands: restore, delete permanently, empty.
//! Each window keeps its own filter, sort, selection and confirm (`View`).
const std = @import("std");
const app = @import("../app/app.zig");
const L = @import("../i18n/i18n.zig").L;
const os = @import("os.zig");
const Explorer = @import("explorer.zig").Explorer;
const Win = @import("window.zig").Win;
const Allocator = std.mem.Allocator;

pub const Item = os.TrashItem;
const Task = os.Task([]Item, Explorer);
const CountTask = os.Task(os.R(u32), Explorer);
const EmptyTask = os.Task(os.R(void), Explorer);

/// The bin's items (all windows share them).
pub const Bin = struct {
    arena: std.heap.ArenaAllocator,
    items: []const Item = &.{},
    /// The trash version the items are of; null before the first load.
    loaded: ?u32 = null,
    loading: bool = false,
    busy: bool = false,
    err: ?[]const u8 = null,

    pub fn init(gpa: Allocator) Bin {
        return .{ .arena = .init(gpa) };
    }

    pub fn deinit(b: *Bin) void {
        b.arena.deinit();
    }
};

pub const SortKey = enum { name, original, deleted, size };
pub const Confirm = enum { none, delete, empty };

/// One window's Recycle Bin view state.
pub const View = struct {
    gpa: Allocator,
    sort: SortKey = .deleted,
    asc: bool = false,
    filter: std.ArrayList(u8) = .empty,
    /// Selected item ids.
    selected: std.ArrayList([]u8) = .empty,
    anchor: ?usize = null,
    confirm: Confirm = .none,
    /// Ids the delete confirm is for.
    confirm_ids: std.ArrayList([]u8) = .empty,

    pub fn init(gpa: Allocator) View {
        return .{ .gpa = gpa };
    }

    pub fn deinit(v: *View) void {
        v.filter.deinit(v.gpa);
        freeIds(v.gpa, &v.selected);
        freeIds(v.gpa, &v.confirm_ids);
    }

    fn freeIds(gpa: Allocator, l: *std.ArrayList([]u8)) void {
        for (l.items) |s| gpa.free(s);
        l.deinit(gpa);
        l.* = .empty;
    }

    pub fn isSelected(v: *const View, id: []const u8) bool {
        for (v.selected.items) |s| if (std.mem.eql(u8, s, id)) return true;
        return false;
    }

    pub fn clearSelection(v: *View) void {
        freeIds(v.gpa, &v.selected);
        v.anchor = null;
    }

    pub fn toggle(v: *View, id: []const u8) void {
        for (v.selected.items, 0..) |s, i| if (std.mem.eql(u8, s, id)) {
            v.gpa.free(v.selected.orderedRemove(i));
            return;
        };
        const copy = v.gpa.dupe(u8, id) catch return;
        v.selected.append(v.gpa, copy) catch v.gpa.free(copy);
    }

    /// A click on row `index` of `list` (Ctrl toggles, Shift extends).
    pub fn click(v: *View, list: []const Item, index: usize, ctrl: bool, shift: bool) void {
        if (index >= list.len) return;
        if (shift and v.anchor != null) {
            const a = @min(v.anchor.?, list.len - 1);
            if (!ctrl) v.clearSelectionKeepAnchor();
            const lo = @min(a, index);
            const hi = @max(a, index);
            for (list[lo .. hi + 1]) |it| if (!v.isSelected(it.id)) v.toggle(it.id);
            return;
        }
        if (ctrl) {
            v.toggle(list[index].id);
        } else {
            v.clearSelection();
            v.toggle(list[index].id);
        }
        v.anchor = index;
    }

    fn clearSelectionKeepAnchor(v: *View) void {
        const a = v.anchor;
        v.clearSelection();
        v.anchor = a;
    }

    pub fn selectAll(v: *View, list: []const Item) void {
        v.clearSelection();
        for (list) |it| v.toggle(it.id);
    }

    /// Drops ids no longer in the bin.
    pub fn prune(v: *View, items: []const Item) void {
        var i: usize = 0;
        while (i < v.selected.items.len) {
            const id = v.selected.items[i];
            const found = for (items) |it| {
                if (std.mem.eql(u8, it.id, id)) break true;
            } else false;
            if (found) i += 1 else v.gpa.free(v.selected.orderedRemove(i));
        }
    }

    pub fn setSort(v: *View, key: SortKey) void {
        if (v.sort == key) {
            v.asc = !v.asc;
        } else {
            v.sort = key;
            v.asc = key == .name or key == .original;
        }
    }

    pub fn setFilter(v: *View, text: []const u8) void {
        v.filter.clearRetainingCapacity();
        v.filter.appendSlice(v.gpa, text) catch {};
    }

    /// Asks before deleting `ids` for good.
    pub fn askDelete(v: *View, ids: []const []const u8) void {
        freeIds(v.gpa, &v.confirm_ids);
        for (ids) |id| {
            const copy = v.gpa.dupe(u8, id) catch return;
            v.confirm_ids.append(v.gpa, copy) catch return v.gpa.free(copy);
        }
        if (v.confirm_ids.items.len > 0) v.confirm = .delete;
    }
};

/// The items shown: filtered by name or original path, sorted.
pub fn visible(a: Allocator, items: []const Item, v: *const View) []Item {
    const q = std.mem.trim(u8, v.filter.items, " \t");
    var out: std.ArrayList(Item) = .empty;
    for (items) |it| {
        if (q.len > 0 and !app.strings.containsIgnoreCase(it.name, q) and !app.strings.containsIgnoreCase(it.original_path, q)) continue;
        out.append(a, it) catch return out.items;
    }
    const Ctx = struct {
        v: *const View,
        fn less(c: @This(), x: Item, y: Item) bool {
            const ord: std.math.Order = switch (c.v.sort) {
                .name => std.ascii.orderIgnoreCase(x.name, y.name),
                .original => std.ascii.orderIgnoreCase(x.original_path, y.original_path),
                .deleted => std.math.order(x.deleted_ms, y.deleted_ms),
                .size => std.math.order(x.size, y.size),
            };
            const o = if (ord == .eq) std.ascii.orderIgnoreCase(x.name, y.name) else ord;
            return if (c.v.asc) o == .lt else o == .gt;
        }
    };
    std.mem.sort(Item, out.items, Ctx{ .v = v }, Ctx.less);
    return out.items;
}

/// Before each frame of a window showing `trash://`: loads the items when
/// the trash version moved.
pub fn sync(ex: *Explorer) void {
    const b = &ex.bin;
    if (b.loading) return;
    if (b.loaded) |v| if (v == ex.shared.trash_version) return;
    const t = Task.create(ex, listWork, listDone) catch return;
    t.seq = ex.shared.trash_version;
    b.loading = true;
    t.submit();
}

fn listWork(t: *Task) anyerror![]Item {
    const ex = t.ex;
    return ex.os.listTrash(ex.os.ctx, t.a(), ex.io);
}

fn listDone(t: *Task, r: anyerror![]Item) void {
    const ex = t.ex;
    const b = &ex.bin;
    b.loading = false;
    b.loaded = @intCast(t.seq);
    _ = b.arena.reset(.retain_capacity);
    b.items = &.{};
    b.err = null;
    const a = b.arena.allocator();
    const list = r catch |e| {
        b.err = a.dupe(u8, @errorName(e)) catch null;
        ex.redraw();
        return;
    };
    const out = a.alloc(Item, list.len) catch return;
    for (list, out) |it, *o| o.* = .{
        .id = a.dupe(u8, it.id) catch "",
        .name = a.dupe(u8, it.name) catch "",
        .original_path = a.dupe(u8, it.original_path) catch "",
        .original_dir = a.dupe(u8, it.original_dir) catch "",
        .is_dir = it.is_dir,
        .size = it.size,
        .deleted_ms = it.deleted_ms,
    };
    b.items = out;
    for (ex.wins.items) |w| w.trash.prune(out);
    ex.redraw();
}

fn countText(gpa: Allocator, n: u32, one: anytype, many: anytype) ?[]u8 {
    var nb: [24]u8 = undefined;
    if (n == 1) return gpa.dupe(u8, L.trash.text(one)) catch null;
    return L.trash.alloc(gpa, many, .{ .count = std.fmt.bufPrint(&nb, "{d}", .{n}) catch "" }) catch null;
}

fn startCount(w: *Win, ids: []const []const u8, restore: bool) void {
    const ex = w.ex;
    if (ids.len == 0 or ex.bin.busy) return;
    const t = CountTask.create(ex, if (restore) restoreWork else deleteWork, countDone) catch return;
    t.serial = w.serial;
    t.flag = restore;
    t.paths = app.strings.dupeList(t.a(), ids) catch return t.discard();
    ex.bin.busy = true;
    t.submit();
}

/// Puts the selected items back where they were deleted from.
pub fn restoreSelected(w: *Win) void {
    restoreIds(w, idsOf(w));
}

pub fn restoreIds(w: *Win, ids: []const []const u8) void {
    startCount(w, ids, true);
}

/// The confirm dialog's "Delete permanently".
pub fn confirmDelete(w: *Win) void {
    const v = &w.trash;
    v.confirm = .none;
    startCount(w, constIds(v.confirm_ids.items), false);
}

fn constIds(l: []const []u8) []const []const u8 {
    return @ptrCast(l);
}

fn idsOf(w: *Win) []const []const u8 {
    return constIds(w.trash.selected.items);
}

fn restoreWork(t: *CountTask) anyerror!os.R(u32) {
    const ex = t.ex;
    return ex.os.restoreTrash(ex.os.ctx, t.a(), ex.io, t.paths);
}

fn deleteWork(t: *CountTask) anyerror!os.R(u32) {
    const ex = t.ex;
    return ex.os.deleteTrash(ex.os.ctx, t.a(), ex.io, t.paths);
}

fn countDone(t: *CountTask, r: anyerror!os.R(u32)) void {
    const ex = t.ex;
    const gpa = ex.gpa;
    ex.bin.busy = false;
    finishChange(ex);
    const w = ex.winBySerial(t.serial) orelse return;
    w.trash.clearSelection();
    const res = r catch |e| return ex.toast(w, @errorName(e), .@"error");
    switch (res) {
        .err => |m| ex.toast(w, m, .@"error"),
        .ok => |n| {
            const msg = (if (t.flag) countText(gpa, n, .restoredOne, .restoredMany) else countText(gpa, n, .deletedOne, .deletedMany)) orelse return;
            defer gpa.free(msg);
            ex.toast(w, msg, .success);
        },
    }
}

/// The empty confirm's "Empty Recycle Bin".
pub fn confirmEmpty(w: *Win) void {
    const ex = w.ex;
    w.trash.confirm = .none;
    if (ex.bin.busy) return;
    const t = EmptyTask.create(ex, emptyWork, emptyDone) catch return;
    t.serial = w.serial;
    ex.bin.busy = true;
    t.submit();
}

fn emptyWork(t: *EmptyTask) anyerror!os.R(void) {
    const ex = t.ex;
    return ex.os.emptyTrash(ex.os.ctx, t.a(), ex.io);
}

fn emptyDone(t: *EmptyTask, r: anyerror!os.R(void)) void {
    const ex = t.ex;
    ex.bin.busy = false;
    finishChange(ex);
    const w = ex.winBySerial(t.serial) orelse return;
    w.trash.clearSelection();
    const res = r catch |e| return ex.toast(w, @errorName(e), .@"error");
    switch (res) {
        .err => |m| ex.toast(w, m, .@"error"),
        .ok => ex.toast(w, L.trash.text(.emptied), .success),
    }
}

fn finishChange(ex: *Explorer) void {
    ex.shared.bumpTrash();
    ex.shared.last_drives_refresh_ms = 0;
    ex.refreshDrives();
    ex.refreshAll();
}

/// "Copy original path".
pub fn copyOriginalPath(w: *Win, path: []const u8) void {
    w.ex.copyText(path);
    const gpa = w.ex.gpa;
    const msg = L.trash.alloc(gpa, .copiedOriginalPath, .{ .path = path }) catch return;
    defer gpa.free(msg);
    w.ex.toast(w, msg, .info);
}

test "trash view filter, sort and selection" {
    const t = std.testing;
    var v = View.init(t.allocator);
    defer v.deinit();
    const items = [_]Item{
        .{ .id = "1", .name = "b.txt", .original_path = "/x/b.txt", .original_dir = "/x", .is_dir = false, .size = 5, .deleted_ms = 10 },
        .{ .id = "2", .name = "A.txt", .original_path = "/y/A.txt", .original_dir = "/y", .is_dir = false, .size = 50, .deleted_ms = 30 },
        .{ .id = "3", .name = "c", .original_path = "/x/c", .original_dir = "/x", .is_dir = true, .size = 0, .deleted_ms = 20 },
    };
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var list = visible(a, &items, &v);
    try t.expectEqualStrings("2", list[0].id);
    v.setSort(.name);
    list = visible(a, &items, &v);
    try t.expectEqualStrings("A.txt", list[0].name);
    v.setSort(.name);
    list = visible(a, &items, &v);
    try t.expectEqualStrings("c", list[0].name);
    v.setSort(.size);
    list = visible(a, &items, &v);
    try t.expectEqualStrings("2", list[0].id);
    v.setFilter("/x");
    list = visible(a, &items, &v);
    try t.expectEqual(@as(usize, 2), list.len);
    v.setFilter("");
    list = visible(a, &items, &v);
    v.click(list, 0, false, false);
    v.click(list, 2, false, true);
    try t.expectEqual(@as(usize, 3), v.selected.items.len);
    v.click(list, 1, true, false);
    try t.expect(!v.isSelected(list[1].id));
    v.prune(items[1..2]);
    try t.expectEqual(@as(usize, 1), v.selected.items.len);
    v.askDelete(&.{"1"});
    try t.expectEqual(Confirm.delete, v.confirm);
}
