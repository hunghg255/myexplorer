//! The window commands the views call: open, clipboard, paste and drops
//! (conflicts asked through `WindowUi`), rename, new entries, delete with a
//! confirm, undo/redo, copy paths, tags, shelf, favorites. Quick backend
//! calls (rename, create, stat) run here; transfers and deletes are jobs
//! polled by the tick.
const std = @import("std");
const app = @import("../app/app.zig");
const fs = @import("../core/fs/fs.zig");
const L = @import("../i18n/i18n.zig").L;
const window = @import("window.zig");
const archive_ops = @import("archive_ops.zig");
const native_errors = @import("native_errors.zig");
const hist_text = @import("hist_text.zig");
const Win = window.Win;
const Allocator = std.mem.Allocator;
const PaneId = app.pane.PaneId;
const FileEntry = fs.FileEntry;

fn toastErr(w: *Win, err: anyerror, subject: []const u8) void {
    const msg = fs.describe(w.ex.gpa, err, subject) catch return;
    defer w.ex.gpa.free(msg);
    w.ex.toast(w, msg, .@"error");
}

fn toastText(w: *Win, msg: []const u8, tone: app.toasts.Tone) void {
    w.ex.toast(w, msg, tone);
}

/// Double click / Enter: folders (and browsable archives) open in the pane,
/// files in their app.
pub fn openEntry(w: *Win, e: FileEntry, pane: ?PaneId) void {
    if (e.is_dir) {
        w.tabs.navigate(e.path, pane, .{}) catch {};
    } else if (app.paths.isArchiveView(e.path)) {
        archive_ops.openInner(w, e.path);
    } else if (app.archive_path.isBrowsable(e.path) and !app.archive_path.is3mf(e.path)) {
        archive_ops.browse(w, e.path, false, pane);
    } else if (!openFile(w, e.path)) {
        const msg = native_errors.openFailed(w.ex.gpa, e.name) catch return;
        defer w.ex.gpa.free(msg);
        toastText(w, msg, .@"error");
    }
    w.ex.redraw();
}

/// A file in its default app: the shell (openExternal), else the hook.
fn openFile(w: *Win, path: []const u8) bool {
    const ex = w.ex;
    var arena: std.heap.ArenaAllocator = .init(ex.gpa);
    defer arena.deinit();
    if (ex.os.launch(ex.os.ctx, arena.allocator(), ex.io, .open, path)) |r| {
        if (r == .ok) return true;
    } else |_| {}
    return ex.openPath(path);
}

pub fn openPrimary(w: *Win, pane: ?PaneId) void {
    const id = w.tabs.resolve(pane);
    const p = w.tabs.paneState(id);
    const focus = p.focus orelse (if (p.selected.items.len > 0) p.selected.items[0] else return);
    for (w.tabs.visibleEntries(id)) |e| if (std.mem.eql(u8, e.path, focus)) return openEntry(w, e, id);
}

pub fn openInNewTab(w: *Win, path: []const u8) void {
    w.tabs.openNewTab(path, null) catch {};
    w.ex.redraw();
}

// Clipboard.

pub fn setClipboard(w: *Win, mode: app.transfers.ClipMode) void {
    var nb: [24]u8 = undefined;
    var arena: std.heap.ArenaAllocator = .init(w.ex.gpa);
    defer arena.deinit();
    const sel = w.selectedPaths(arena.allocator()) catch return;
    @import("shell_actions.zig").writeClipboard(w.ex, mode, sel);
    const n = w.ex.clipboard.set(mode, sel) catch return;
    if (n == 0) return;
    const gpa = w.ex.gpa;
    const msg = switch (mode) {
        .copy => if (n == 1) gpa.dupe(u8, L.actions.text(.copiedOne)) else L.actions.alloc(gpa, .copiedMany, .{ .count = num(&nb, n) }),
        .cut => if (n == 1) gpa.dupe(u8, L.actions.text(.cutOne)) else L.actions.alloc(gpa, .cutMany, .{ .count = num(&nb, n) }),
    } catch return;
    defer gpa.free(msg);
    toastText(w, msg, .info);
}

/// Ctrl+V: pastes the clipboard (else the OS clipboard's files) into the
/// active pane's folder.
pub fn paste(w: *Win) void {
    const dest = w.tabs.currentPath();
    if (app.paths.isNonDirectoryPath(dest)) return;
    @import("shell_actions.zig").pasteInto(w, dest);
}

/// Copy or move `sources` into `dest`, asking about name conflicts first.
pub fn startTransfer(w: *Win, kind: fs.TransferKind, sources: []const []const u8, dest: []const u8, from_cut: bool) void {
    if (w.pending != null or w.ui.conflict != null) return toastText(w, L.actions.text(.finishConflictFirst), .warning);
    var planner = (app.transfer_flow.Planner.init(w.ex.gpa, kind, sources, dest) catch return) orelse return;
    var stat = w.ex.backend.statEntries(w.ex.gpa, planner.probePaths()) catch {
        planner.deinit();
        return;
    };
    defer stat.deinit();
    planner.setStat(stat.entries) catch {
        planner.deinit();
        return;
    };
    w.pending = .{ .planner = planner, .kind = kind, .from_cut = from_cut };
    step(w, w.pending.?.planner.next());
}

fn step(w: *Win, s: anyerror!app.transfer_flow.Step) void {
    const p = &(w.pending orelse return);
    const st = s catch {
        finishPending(w);
        return;
    };
    switch (st) {
        .ask => |prompt| w.ui.askConflict(prompt) catch finishPending(w),
        .cancelled => finishPending(w),
        .ready => |plan| {
            launch(w, p.kind, plan, p.planner.dest);
            finishPending(w);
        },
    }
    w.ex.redraw();
}

fn finishPending(w: *Win) void {
    if (w.pending) |*p| p.planner.deinit();
    w.pending = null;
}

/// The conflict dialog answered.
pub fn answerConflict(w: *Win, choice: app.ui_state.ConflictChoice, apply_all: bool) void {
    w.ui.resolveConflict(choice, apply_all);
    const ans = w.ui.takeConflictAnswer() orelse return;
    if (archive_ops.answerConflict(w, ans)) return;
    const p = &(w.pending orelse return);
    step(w, p.planner.answer(ans));
}

fn launch(w: *Win, kind: fs.TransferKind, plan: []const fs.TransferPlanItem, dest: []const u8) void {
    if (plan.len == 0) return;
    const ex = w.ex;
    const gpa = ex.gpa;
    const wid = gpa.dupe(u8, w.id) catch return;
    const d = gpa.dupe(u8, dest) catch {
        gpa.free(wid);
        return;
    };
    const task = app.transfer_flow.Task.start(ex.backend, &ex.transfers, kind, plan, d, wid, ex.now()) catch |e| {
        gpa.free(wid);
        gpa.free(d);
        return toastErr(w, e, app.paths.folderTitle(dest));
    };
    ex.tasks.append(gpa, .{ .task = task, .win_serial = w.serial, .window_id = wid, .dest = d }) catch {
        gpa.free(wid);
        gpa.free(d);
        return;
    };
    // The task keeps pointers to its slot's strings.
    const slot = &ex.tasks.items[ex.tasks.items.len - 1];
    slot.task.window_id = slot.window_id;
    slot.task.dest = slot.dest;
    ex.ensureTick();
    // Without workers (tests) the job is already done: poll at once.
    ex.tick();
}

pub fn cancelTransfer(w: *Win, key: []const u8) void {
    const a = w.ex.transfers.markCancelling(key) orelse return;
    switch (a.kind) {
        .delete, .trash => w.ex.backend.cancelDelete(a.job_id),
        .compress, .extract => w.ex.archives.cancel(@intCast(a.job_id)),
        .copy, .move => w.ex.backend.cancelTransfer(a.job_id),
    }
}

pub fn togglePauseTransfer(w: *Win, key: []const u8) void {
    const paused = w.ex.transfers.togglePause(key) orelse return;
    const a = w.ex.transfers.get(key) orelse return;
    w.ex.backend.pauseTransfer(a.job_id, paused);
}

/// Copies or moves the selection of `from` into the other pane's folder.
pub fn toOtherPane(w: *Win, from: PaneId, kind: fs.TransferKind) void {
    var arena: std.heap.ArenaAllocator = .init(w.ex.gpa);
    defer arena.deinit();
    const tab = w.tabs.activeTab();
    if (!tab.dual_pane) return;
    const other = tab.paneConst(if (from == .left) .right else .left).path;
    const sel = w.tabs.paneState(from).selected.items;
    const srcs = app.strings.dupeList(arena.allocator(), sel) catch return;
    const dest = arena.allocator().dupe(u8, other) catch return;
    startTransfer(w, kind, srcs, dest, false);
}

// Rename, create, delete.

/// Enter / blur in the inline rename field.
pub fn commitRename(w: *Win) void {
    const gpa = w.ex.gpa;
    const r = (w.ui.commitInlineRename() catch return) orelse return;
    defer {
        app.strings.freeEntry(gpa, r.entry);
        gpa.free(r.new_name);
    }
    fs.validateEntryName(r.new_name) catch |e| return toastErr(w, e, r.new_name);
    const new_path = w.ex.backend.renameEntry(gpa, r.entry.path, r.new_name) catch |e| return toastErr(w, e, r.entry.name);
    defer gpa.free(new_path);
    w.ex.history.push(.rename, &.{.{ .from = r.entry.path, .to = new_path }}) catch {};
    if (app.paths.parentDir(new_path)) |d| w.ex.git.invalidate(d);
    w.ex.tags.migrateMoved(&.{.{ .from = r.entry.path, .to = new_path }}) catch {};
    const pane = w.tabs.activePane();
    w.tabs.selectOnly(new_path, pane) catch {};
    w.tabs.selection_scroll_seq +%= 1;
    w.ex.refreshAll();
}

/// Starts renaming the focused entry of the active pane (F2).
pub fn startRename(w: *Win) void {
    const e = w.tabs.primarySelectedEntry() orelse return;
    w.ui.startInlineRename(e, w.tabs.activePane(), w.tabs.currentPath()) catch {};
    w.view.panes[@backingInt(w.tabs.activePane())].beginRename(e);
    w.ex.redraw();
}

/// The new folder / new file dialog's name.
pub fn createEntry(w: *Win, name_raw: []const u8, folder: bool) bool {
    const gpa = w.ex.gpa;
    const name = app.strings.trim(name_raw);
    if (name.len == 0) {
        toastText(w, L.dialogs.text(.enterName), .warning);
        return false;
    }
    fs.validateEntryName(name) catch |e| {
        toastErr(w, e, name);
        return false;
    };
    const dir = w.tabs.currentPath();
    if (app.paths.isNonDirectoryPath(dir)) {
        toastText(w, L.actions.text(.cannotCreateInView), .warning);
        return false;
    }
    const p = w.ex.backend.createEntry(gpa, dir, name, folder) catch |e| {
        toastErr(w, e, name);
        return false;
    };
    defer gpa.free(p);
    w.tabs.selectOnly(p, null) catch {};
    w.tabs.selection_scroll_seq +%= 1;
    w.ex.sizes.invalidateDir(dir);
    w.ex.git.invalidate(dir);
    w.ex.refreshAll();
    return true;
}

/// Delete / Shift+Delete: asks before deleting for good.
pub fn requestDelete(w: *Win) void {
    const gpa = w.ex.gpa;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    if (app.paths.isNonDirectoryPath(w.tabs.currentPath()) and !app.paths.isTagView(w.tabs.currentPath())) return;
    const sel = w.selectedPaths(arena.allocator()) catch return;
    if (sel.len == 0) return;
    const owned = gpa.alloc([]const u8, sel.len) catch return;
    var n: usize = 0;
    for (sel) |s| {
        owned[n] = gpa.dupe(u8, s) catch break;
        n += 1;
    }
    // The dialog's title is formatted from this name (one item) or the count.
    const names = gpa.dupe(u8, if (sel.len == 1) app.paths.folderTitle(sel[0]) else "");
    const title = names catch {
        app.strings.freeSlices(gpa, owned[0..n]);
        gpa.free(owned);
        return;
    };
    w.clearConfirm();
    w.confirm = .{ .paths = owned[0..n], .names = title };
    w.ex.redraw();
}

/// The confirm dialog's Delete.
pub fn confirmDelete(w: *Win) void {
    const c = w.confirm orelse return;
    const ex = w.ex;
    w.confirm = null;
    defer ex.gpa.free(c.names);
    ex.git.unwatchUnder(c.paths);
    const job = ex.backend.startDelete(c.paths) catch |e| {
        app.strings.freeSlices(ex.gpa, c.paths);
        return toastErr(w, e, "");
    };
    var slot: @import("explorer.zig").DeleteSlot = .{ .job = job, .win_serial = w.serial, .paths = c.paths, .key = undefined, .key_len = 0 };
    slot.key_len = (std.fmt.bufPrint(&slot.key, "delete:{d}", .{job}) catch unreachable).len;
    ex.deletes.append(ex.gpa, slot) catch {
        app.strings.freeSlices(ex.gpa, c.paths);
        return;
    };
    ex.transfers.beginTask();
    ex.ensureTick();
    ex.tick();
}

// History.

pub fn undoRedo(w: *Win, dir: app.history.Direction) void {
    var nb: [24]u8 = undefined;
    var nb2: [24]u8 = undefined;
    const ex = w.ex;
    // The label in the shown language, taken before the record moves.
    const pending = if (dir == .undo) ex.history.undoLabel() else ex.history.redoLabel();
    const shown_label: ?[]u8 = if (pending) |l| hist_text.alloc(ex.gpa, l) catch null else null;
    defer if (shown_label) |l| ex.gpa.free(l);
    var out = (ex.history.replayBlocking(ex.backend, dir, ex.now()) catch |e| return toastErr(w, e, "")) orelse return;
    defer out.deinit(ex.gpa);
    if (out.moves(ex.gpa)) |mv| {
        defer ex.gpa.free(mv);
        ex.tags.migrateMoved(mv) catch {};
    } else |_| {}
    for (out.completed) |p| {
        if (out.gonePath(p)) |g| for (ex.wins.items) |o| o.tabs.removePathsFromSelection(&.{g}) catch {};
        if (app.paths.parentDir(p.from)) |d| ex.sizes.invalidateDir(d);
        if (app.paths.parentDir(p.to)) |d| ex.sizes.invalidateDir(d);
    }
    const gpa = ex.gpa;
    const msg = if (out.failure) |f|
        (if (dir == .undo)
            L.actions.alloc(gpa, .undoFailed, .{ .action = shown_label orelse out.label(), .done = num(&nb, out.completed.len), .total = num(&nb2, out.total), .@"error" = native_errors.shown(f) })
        else
            L.actions.alloc(gpa, .redoFailed, .{ .action = shown_label orelse out.label(), .done = num(&nb, out.completed.len), .total = num(&nb2, out.total), .@"error" = native_errors.shown(f) }))
    else if (dir == .undo)
        L.actions.alloc(gpa, .undid, .{ .action = shown_label orelse out.label() })
    else
        L.actions.alloc(gpa, .redid, .{ .action = shown_label orelse out.label() });
    if (msg) |m| {
        defer gpa.free(m);
        toastText(w, m, if (out.failure != null) .@"error" else .success);
    } else |_| {}
    ex.refreshAll();
}

// Paths, tags, shelf, favorites.

/// Ctrl+Shift+C: the selection's paths, else the folder's.
pub fn copyPaths(w: *Win) void {
    var nb: [24]u8 = undefined;
    const gpa = w.ex.gpa;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var sel = w.selectedPaths(a) catch return;
    if (sel.len == 0) {
        const cur = w.tabs.currentPath();
        if (app.paths.isNonDirectoryPath(cur)) return;
        sel = a.dupe([]const u8, &.{cur}) catch return;
    }
    const text = std.mem.join(a, "\r\n", sel) catch return;
    w.ex.copyText(text);
    const msg = (if (sel.len == 1)
        L.actions.alloc(gpa, .copiedPath, .{ .path = sel[0] })
    else
        L.actions.alloc(gpa, .copiedPathsMany, .{ .count = num(&nb, sel.len) })) catch return;
    defer gpa.free(msg);
    toastText(w, msg, .info);
}

pub fn toggleTag(w: *Win, color: app.tags.Color) void {
    var arena: std.heap.ArenaAllocator = .init(w.ex.gpa);
    defer arena.deinit();
    const sel = w.selectedPaths(arena.allocator()) catch return;
    if (sel.len == 0) return;
    w.ex.tags.toggleTag(sel, color) catch {};
    w.ex.saveNow();
    w.ex.redraw();
}

pub fn clearTags(w: *Win) void {
    var arena: std.heap.ArenaAllocator = .init(w.ex.gpa);
    defer arena.deinit();
    const sel = w.selectedPaths(arena.allocator()) catch return;
    w.ex.tags.clearTags(sel) catch {};
    w.ex.saveNow();
    w.ex.redraw();
}

pub fn addToShelf(w: *Win) void {
    var nb: [24]u8 = undefined;
    const gpa = w.ex.gpa;
    const entries = w.tabs.selectedEntries(gpa) catch return;
    defer gpa.free(entries);
    const r = w.ex.shelf.addEntries(entries, w.id) catch return;
    const msg = switch (r) {
        .none => return,
        .already => gpa.dupe(u8, L.shelf.text(.alreadyInShelf)),
        .one => |name| L.shelf.alloc(gpa, .addedOne, .{ .name = name }),
        .many => |n| L.shelf.alloc(gpa, .addedMany, .{ .count = num(&nb, n) }),
    } catch return;
    defer gpa.free(msg);
    toastText(w, msg, .success);
}

/// Pins (or unpins) `path` in Favorites.
pub fn toggleFavorite(w: *Win, path: []const u8) void {
    if (app.paths.isNonDirectoryPath(path)) return;
    _ = w.ex.prefs.toggleFavorite(path, null) catch {};
    w.ex.saveNow();
    w.ex.redraw();
}

/// Pins the selected folders, else the current folder.
pub fn pinSelection(w: *Win) void {
    var nb: [24]u8 = undefined;
    const gpa = w.ex.gpa;
    const entries = w.tabs.selectedEntries(gpa) catch return;
    defer gpa.free(entries);
    var pinned: usize = 0;
    for (entries) |e| if (e.is_dir and !w.ex.prefs.isFavorite(e.path)) {
        _ = w.ex.prefs.toggleFavorite(e.path, null) catch continue;
        pinned += 1;
    };
    if (entries.len == 0) return toggleFavorite(w, w.tabs.currentPath());
    if (pinned == 0) return toastText(w, (if (entries.len > 0 and entries[0].is_dir) L.actions.text(.alreadyPinned) else L.actions.text(.onlyFoldersPinned)), .info);
    const msg = (if (pinned == 1) gpa.dupe(u8, L.actions.text(.pinnedOne)) else L.actions.alloc(gpa, .pinnedMany, .{ .count = num(&nb, pinned) })) catch return;
    defer gpa.free(msg);
    w.ex.saveNow();
    toastText(w, msg, .success);
}

/// A file drag let go on a folder target.
pub fn dropInto(w: *Win, sources: []const []const u8, dest: []const u8, copy: bool) void {
    const gpa = w.ex.gpa;
    const plan = app.transfer_flow.planDrop(gpa, sources, dest) catch return;
    switch (plan) {
        .none => {},
        .extract => archive_ops.extractSelected(w, sources, dest, null),
        .transfer => |list| {
            defer gpa.free(list);
            startTransfer(w, if (copy) .copy else .move, list, dest, false);
        },
    }
}

/// A number as i18n arguments take it (text), in `buf`.
fn num(buf: *[24]u8, v: anytype) []const u8 {
    return std.fmt.bufPrint(buf, "{d}", .{v}) catch "";
}
