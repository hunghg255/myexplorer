//! More window commands: the shelf (toggle, add, copy / move here,
//! remove, clear), batch rename (planner preview, two-phase rename with
//! one undo record), folder sizes, DiskTree entry points and reveal.
const std = @import("std");
const app = @import("../app/app.zig");
const fs = @import("../core/fs/fs.zig");
const L = @import("../i18n/i18n.zig").L;
const window = @import("window.zig");
const actions = @import("actions.zig");
const Win = window.Win;
const Allocator = std.mem.Allocator;
const PaneId = app.pane.PaneId;
const FileEntry = fs.FileEntry;

fn num(buf: *[24]u8, v: anytype) []const u8 {
    return std.fmt.bufPrint(buf, "{d}", .{v}) catch "";
}

// Shelf.

pub fn toggleShelf(w: *Win) void {
    w.ex.shelf.toggle(w.id) catch {};
    w.ex.redraw();
}

/// Paths dropped on the shelf (from panes or other apps).
pub fn addPathsToShelf(w: *Win, paths: []const []const u8) void {
    var nb: [24]u8 = undefined;
    const gpa = w.ex.gpa;
    const missing = w.ex.shelf.missingPaths(gpa, paths) catch return;
    defer gpa.free(missing);
    var stat = w.ex.backend.statEntries(gpa, missing) catch return;
    defer stat.deinit();
    const r = w.ex.shelf.addPaths(paths, stat.entries, w.id) catch return;
    const msg = switch (r) {
        .none => return,
        .already => gpa.dupe(u8, L.shelf.text(.alreadyInShelf)),
        .one => |name| L.shelf.alloc(gpa, .addedOne, .{ .name = name }),
        .many => |n| L.shelf.alloc(gpa, .addedMany, .{ .count = num(&nb, n) }),
    } catch return;
    defer gpa.free(msg);
    w.ex.toast(w, msg, .success);
}

/// "Copy here" / "Move here": the shelf's items into the active folder.
pub fn shelfToCurrent(w: *Win, kind: fs.TransferKind) void {
    const dest = w.tabs.currentPath();
    if (!app.shelf.canTransferTo(dest)) return w.ex.toast(w, L.shelf.text(.openFolderToTransfer), .warning);
    const gpa = w.ex.gpa;
    const list = w.ex.shelf.transferPaths(gpa) catch return;
    defer gpa.free(list);
    if (list.len == 0) return;
    // The planner copies what it keeps; the shelf may change meanwhile.
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const copy = app.strings.dupeList(arena.allocator(), list) catch return;
    const d = arena.allocator().dupe(u8, dest) catch return;
    actions.startTransfer(w, kind, copy, d, false);
}

pub fn removeFromShelf(w: *Win, path: []const u8) void {
    w.ex.shelf.remove(path);
    w.ex.redraw();
}

pub fn clearShelf(w: *Win) void {
    w.ex.shelf.clear();
    w.ex.redraw();
}

// Rename.

/// F2 / Rename: two or more selected open the batch rename dialog.
pub fn rename(w: *Win) void {
    const n = w.tabs.currentPane().selected.items.len;
    if (app.paths.isNonDirectoryPath(w.tabs.currentPath())) return;
    switch (app.ui_state.renameMode(n)) {
        .none => {},
        .inline_rename => actions.startRename(w),
        .batch => openBatchRename(w),
    }
}

pub fn openBatchRename(w: *Win) void {
    const gpa = w.ex.gpa;
    const entries = w.tabs.selectedEntries(gpa) catch return;
    defer gpa.free(entries);
    if (entries.len == 0) return;
    w.ui.openDialog(.{ .batch_rename = .{ .entries = entries } }) catch {};
    w.ex.redraw();
}

/// The other names of the folder `entries` live in (for collision checks).
pub fn siblingNames(w: *Win, a: Allocator) []const []const u8 {
    const v = w.pv(w.tabs.activePane());
    const l = v.listing orelse return &.{};
    const out = a.alloc([]const u8, l.entries.len) catch return &.{};
    for (l.entries, out) |e, *o| o.* = e.name;
    return out;
}

/// Applies a batch rename plan (ready items only); one undo record.
/// Returns false (and toasts) when it failed and was rolled back.
pub fn applyBatchRename(w: *Win, plan: *const app.batch_rename.Plan) bool {
    const ex = w.ex;
    const gpa = ex.gpa;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var items: std.ArrayList(app.history.RenameItem) = .empty;
    for (plan.items) |it| if (it.status == .ready) items.append(a, .{ .from = it.entry.path, .to_name = it.next_name }) catch return false;
    if (items.items.len == 0) return true;
    const pairs = app.history.twoPhaseRename(gpa, ex.backend, items.items, ex.now()) catch |e| {
        const msg = fs.describe(gpa, e, "") catch return false;
        defer gpa.free(msg);
        ex.toast(w, msg, .@"error");
        return false;
    };
    defer app.history.freePairs(gpa, pairs);
    ex.history.push(.rename, pairs) catch {};
    ex.tags.migrateMoved(pairs) catch {};
    const sel = a.alloc([]const u8, pairs.len) catch return true;
    for (pairs, sel) |p, *o| o.* = p.to;
    w.tabs.setSelection(sel, null, null, if (sel.len > 0) sel[0] else null) catch {};
    if (app.paths.parentDir(pairs[0].to)) |d| {
        ex.sizes.invalidateDir(d);
        ex.git.invalidate(d);
    }
    ex.refreshAll();
    return true;
}

// Folder sizes.

/// Calculates the sizes of the selected folders, else of every folder shown.
pub fn calculateFolderSizes(w: *Win, pane: ?PaneId) void {
    const ex = w.ex;
    const id = w.tabs.resolve(pane);
    const gpa = ex.gpa;
    const chosen = w.tabs.selectedEntries(gpa) catch return;
    defer gpa.free(chosen);
    var any_dir = false;
    for (chosen) |e| if (e.is_dir) {
        any_dir = true;
    };
    const list = if (any_dir and id == w.tabs.activePane()) chosen else w.tabs.visibleEntries(id);
    ex.sizes.calculate(ex.backend, list, .{ .force = true }) catch {};
    ex.ensureTick();
    ex.redraw();
}

// DiskTree.

/// Opens (or reuses) the DiskTree tab of `path` (default: the current folder).
pub fn openDiskTree(w: *Win, path: ?[]const u8) void {
    if (!w.ex.prefs.disk_tree_enabled) return;
    w.tabs.openDiskTree(path) catch {};
    w.ex.redraw();
}

/// Opens `path` in a new tab: a folder itself, a file selected in its folder.
pub fn reveal(w: *Win, path: []const u8, is_dir: bool) void {
    if (is_dir) {
        w.tabs.openNewTab(path, null) catch {};
    } else if (app.paths.parentDir(path)) |parent| {
        w.tabs.openNewTab(parent, path) catch {};
        w.tabs.selection_scroll_seq +%= 1;
    }
    w.ex.redraw();
}

/// Deletes `path` permanently (after the confirm), from DiskTree.
pub fn requestDeletePath(w: *Win, path: []const u8) void {
    const gpa = w.ex.gpa;
    const owned = gpa.alloc([]const u8, 1) catch return;
    owned[0] = gpa.dupe(u8, path) catch return gpa.free(owned);
    const title = gpa.dupe(u8, app.paths.folderTitle(path)) catch {
        gpa.free(owned[0]);
        gpa.free(owned);
        return;
    };
    w.clearConfirm();
    w.confirm = .{ .paths = owned, .names = title };
    w.ex.redraw();
}
