//! Per-window action UI (VeloFiles `WindowActionUi`): the open dialog, inline
//! rename, Quick Look, Properties, the transfer conflict prompt and the
//! archive password prompt, plus the window's toasts. TS promises become
//! "ask" + "take answer": the flow that asked polls `takeConflictAnswer` /
//! `takePasswordAnswer` after the user answers.
const std = @import("std");
const types = @import("../core/fs/types.zig");
const str = @import("strings.zig");
const paths = @import("paths.zig");
const archive_path = @import("archive_path.zig");
const pane_mod = @import("pane.zig");
const Toasts = @import("toasts.zig").Toasts;
const Allocator = std.mem.Allocator;
const FileEntry = types.FileEntry;

pub const Dialog = union(enum) {
    new_folder,
    new_file,
    batch_rename: struct { entries: []const FileEntry },
    compress: struct { paths: []const []const u8, default_name: []const u8, pane: pane_mod.PaneId },
    extract: struct { entry: FileEntry, default_dest_dir: []const u8, pane: pane_mod.PaneId },
    archive_password: struct { archive_path: []const u8, archive_name: []const u8, invalid_attempt: bool },
};

pub const InlineRename = struct { pane: pane_mod.PaneId, entry: FileEntry };

pub const ConflictChoice = enum { overwrite, skip, keep_both, cancel };
pub const ConflictKind = enum { copy, move, extract };

pub const ConflictPrompt = struct {
    kind: ConflictKind,
    dest_dir: []const u8,
    source: FileEntry,
    existing: FileEntry,
    source_folder_label: ?[]const u8 = null,
    dest_folder_label: ?[]const u8 = null,
    /// 0-based position of this conflict among `total_conflicts`.
    conflict_index: usize,
    total_conflicts: usize,
};

pub const ConflictAnswer = struct { choice: ConflictChoice, apply_all: bool };

/// Null password = cancelled.
pub const PasswordAnswer = struct { password: ?[]u8 };

/// Quick Look is off for archives that open as folders.
pub fn quickLookDisabled(e: FileEntry) bool {
    return !e.is_dir and archive_path.isBrowsable(e.path);
}

pub const WindowUi = struct {
    gpa: Allocator,
    toasts: Toasts,
    dialog: ?Dialog = null,
    dialog_arena: std.heap.ArenaAllocator,
    inline_rename: ?InlineRename = null,
    inline_draft: std.ArrayList(u8) = .empty,
    quick_look: ?FileEntry = null,
    properties: ?FileEntry = null,
    conflict: ?ConflictPrompt = null,
    conflict_arena: std.heap.ArenaAllocator,
    conflict_answer: ?ConflictAnswer = null,
    password_waiting: bool = false,
    password_answer: ?PasswordAnswer = null,
    version: u32 = 0,

    pub fn init(gpa: Allocator) WindowUi {
        return .{ .gpa = gpa, .toasts = .init(gpa), .dialog_arena = .init(gpa), .conflict_arena = .init(gpa) };
    }

    pub fn deinit(u: *WindowUi) void {
        u.toasts.deinit();
        u.dialog_arena.deinit();
        u.conflict_arena.deinit();
        u.cancelInlineRename();
        u.inline_draft.deinit(u.gpa);
        u.setEntry(&u.quick_look, null) catch {};
        u.setEntry(&u.properties, null) catch {};
        u.dropPasswordAnswer();
    }

    fn changed(u: *WindowUi) void {
        u.version +%= 1;
    }

    fn setEntry(u: *WindowUi, slot: *?FileEntry, e: ?FileEntry) !void {
        const next = if (e) |x| try str.cloneEntry(u.gpa, x) else null;
        if (slot.*) |old| str.freeEntry(u.gpa, old);
        slot.* = next;
        u.changed();
    }

    // Dialogs.

    /// Opens `d`, deep-copying its data. An open password prompt is cancelled.
    pub fn openDialog(u: *WindowUi, d: Dialog) !void {
        if (u.password_waiting) u.answerPassword(null) catch {};
        var arena: std.heap.ArenaAllocator = .init(u.gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        const copy: Dialog = switch (d) {
            .new_folder, .new_file => d,
            .batch_rename => |x| blk: {
                const list = try a.alloc(FileEntry, x.entries.len);
                for (x.entries, list) |e, *o| o.* = try str.cloneEntry(a, e);
                break :blk .{ .batch_rename = .{ .entries = list } };
            },
            .compress => |x| .{ .compress = .{ .paths = try str.dupeList(a, x.paths), .default_name = try a.dupe(u8, x.default_name), .pane = x.pane } },
            .extract => |x| .{ .extract = .{ .entry = try str.cloneEntry(a, x.entry), .default_dest_dir = try a.dupe(u8, x.default_dest_dir), .pane = x.pane } },
            .archive_password => |x| .{ .archive_password = .{ .archive_path = try a.dupe(u8, x.archive_path), .archive_name = try a.dupe(u8, x.archive_name), .invalid_attempt = x.invalid_attempt } },
        };
        u.dialog_arena.deinit();
        u.dialog_arena = arena;
        u.dialog = copy;
        u.changed();
    }

    /// New folder / new file only make sense in a real folder.
    pub fn openNewEntryDialog(u: *WindowUi, current_path: []const u8, folder: bool) !void {
        if (paths.isNonDirectoryPath(current_path)) return;
        try u.openDialog(if (folder) .new_folder else .new_file);
    }

    pub fn closeDialog(u: *WindowUi) void {
        if (u.password_waiting or (u.dialog != null and u.dialog.? == .archive_password)) {
            u.answerPassword(null) catch {};
            return;
        }
        u.clearDialog();
    }

    fn clearDialog(u: *WindowUi) void {
        u.dialog = null;
        _ = u.dialog_arena.reset(.free_all);
        u.changed();
    }

    // Archive password prompt.

    pub fn askArchivePassword(u: *WindowUi, archive: []const u8, name: []const u8, invalid_attempt: bool) !void {
        if (u.password_waiting) try u.answerPassword(null);
        u.dropPasswordAnswer();
        try u.openDialog(.{ .archive_password = .{ .archive_path = archive, .archive_name = name, .invalid_attempt = invalid_attempt } });
        u.password_waiting = true;
    }

    /// The user's answer (null = cancel). Closes the password dialog.
    pub fn answerPassword(u: *WindowUi, password: ?[]const u8) !void {
        const was_waiting = u.password_waiting;
        u.password_waiting = false;
        if (u.dialog != null and u.dialog.? == .archive_password) u.clearDialog();
        if (!was_waiting) return;
        u.dropPasswordAnswer();
        u.password_answer = .{ .password = if (password) |p| try u.gpa.dupe(u8, p) else null };
    }

    /// The answer, once given (caller frees the password).
    pub fn takePasswordAnswer(u: *WindowUi) ?PasswordAnswer {
        defer u.password_answer = null;
        return u.password_answer;
    }

    fn dropPasswordAnswer(u: *WindowUi) void {
        if (u.password_answer) |a| if (a.password) |p| u.gpa.free(p);
        u.password_answer = null;
    }

    // Conflict prompt.

    pub fn askConflict(u: *WindowUi, p: ConflictPrompt) !void {
        var arena: std.heap.ArenaAllocator = .init(u.gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        var copy = p;
        copy.dest_dir = try a.dupe(u8, p.dest_dir);
        copy.source = try str.cloneEntry(a, p.source);
        copy.existing = try str.cloneEntry(a, p.existing);
        if (p.source_folder_label) |l| copy.source_folder_label = try a.dupe(u8, l);
        if (p.dest_folder_label) |l| copy.dest_folder_label = try a.dupe(u8, l);
        u.conflict_arena.deinit();
        u.conflict_arena = arena;
        u.conflict = copy;
        u.conflict_answer = null;
        u.changed();
    }

    pub fn resolveConflict(u: *WindowUi, choice: ConflictChoice, apply_all: bool) void {
        const had = u.conflict != null;
        u.conflict = null;
        _ = u.conflict_arena.reset(.free_all);
        if (had) u.conflict_answer = .{ .choice = choice, .apply_all = apply_all };
        u.changed();
    }

    pub fn cancelConflict(u: *WindowUi) void {
        u.resolveConflict(.cancel, false);
    }

    pub fn takeConflictAnswer(u: *WindowUi) ?ConflictAnswer {
        defer u.conflict_answer = null;
        return u.conflict_answer;
    }

    // Inline rename.

    /// Starts renaming `entry` in place (not in archive or virtual views).
    pub fn startInlineRename(u: *WindowUi, entry: FileEntry, pane: pane_mod.PaneId, current_path: []const u8) !void {
        if (paths.isNonDirectoryPath(current_path)) return;
        const e = try str.cloneEntry(u.gpa, entry);
        u.cancelInlineRename();
        u.inline_rename = .{ .pane = pane, .entry = e };
        u.inline_draft.clearRetainingCapacity();
        try u.inline_draft.appendSlice(u.gpa, e.name);
        u.changed();
    }

    pub fn setInlineDraft(u: *WindowUi, text: []const u8) !void {
        u.inline_draft.clearRetainingCapacity();
        try u.inline_draft.appendSlice(u.gpa, text);
    }

    pub fn isInlineRenaming(u: *const WindowUi, pane: pane_mod.PaneId, path: []const u8) bool {
        const r = u.inline_rename orelse return false;
        return r.pane == pane and std.mem.eql(u8, r.entry.path, path);
    }

    pub fn cancelInlineRename(u: *WindowUi) void {
        if (u.inline_rename) |r| str.freeEntry(u.gpa, r.entry);
        u.inline_rename = null;
        u.changed();
    }

    /// Ends the rename and returns the trimmed new name to apply, or null
    /// when unchanged or empty. Caller frees both (`strings.freeEntry`).
    pub fn commitInlineRename(u: *WindowUi) !?struct { entry: FileEntry, new_name: []u8 } {
        const r = u.inline_rename orelse return null;
        const name = str.trim(u.inline_draft.items);
        if (name.len == 0 or std.mem.eql(u8, name, r.entry.name)) {
            u.cancelInlineRename();
            return null;
        }
        const out = try u.gpa.dupe(u8, name);
        u.inline_rename = null;
        u.changed();
        return .{ .entry = r.entry, .new_name = out };
    }

    // Quick Look and Properties.

    pub fn openQuickLook(u: *WindowUi, e: ?FileEntry) !void {
        const target = e orelse return;
        if (quickLookDisabled(target)) return;
        try u.setEntry(&u.quick_look, target);
    }

    pub fn closeQuickLook(u: *WindowUi) void {
        u.setEntry(&u.quick_look, null) catch unreachable;
    }

    pub fn toggleQuickLook(u: *WindowUi, primary: ?FileEntry) !void {
        if (u.quick_look != null) u.closeQuickLook() else try u.openQuickLook(primary);
    }

    /// Steps through `visible` (wrapping, skipping archives). Returns the new
    /// entry for the caller to select, or null when nothing moved.
    pub fn stepQuickLook(u: *WindowUi, visible: []const FileEntry, delta: i2) !?FileEntry {
        const cur = u.quick_look orelse return null;
        if (visible.len <= 1) return null;
        const idx = for (visible, 0..) |e, i| {
            if (std.mem.eql(u8, e.path, cur.path)) break i;
        } else return null;
        const n: i64 = @intCast(visible.len);
        var step: i64 = 1;
        while (step <= n) : (step += 1) {
            const at: usize = @intCast(@mod(@as(i64, @intCast(idx)) + delta * step, n));
            const c = visible[at];
            if (quickLookDisabled(c)) continue;
            if (std.mem.eql(u8, c.path, cur.path)) return null;
            try u.setEntry(&u.quick_look, c);
            return c;
        }
        return null;
    }

    pub fn openProperties(u: *WindowUi, e: ?FileEntry) !void {
        try u.setEntry(&u.properties, e orelse return);
    }

    /// Properties of a folder: its stat entry when found, else a synthetic one.
    pub fn openFolderProperties(u: *WindowUi, folder: []const u8, stat: ?FileEntry) !void {
        if (folder.len == 0 or paths.isNonDirectoryPath(folder)) return;
        try u.setEntry(&u.properties, stat orelse .{ .name = paths.folderTitle(folder), .path = folder, .is_dir = true, .is_hidden = false, .size = 0, .modified_ms = 0, .extension = "", .kind = .folder });
    }

    pub fn closeProperties(u: *WindowUi) void {
        u.setEntry(&u.properties, null) catch unreachable;
    }
};

/// Two or more selected: the batch rename dialog; one: inline rename.
pub fn renameMode(selected: usize) enum { none, inline_rename, batch } {
    return switch (selected) {
        0 => .none,
        1 => .inline_rename,
        else => .batch,
    };
}

test {
    _ = @import("ui_state_test.zig");
}
