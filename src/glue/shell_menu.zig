//! The Windows shell's part of our context menus (VeloFiles'
//! ShellContextMenu.tsx): when an entry or blank-area menu opens, the
//! shell's verbs are queried on a job; the menu shows the pinned verbs and
//! packaged commands in its main part and the rest under "More options",
//! with icons, submenus and shortcuts. Invoking a row runs it in the
//! shell's session; Shift+right-click (or Shift+F10) shows the native menu.
const std = @import("std");
const app = @import("../app/app.zig");
const os = @import("os.zig");
const Explorer = @import("explorer.zig").Explorer;
const Win = @import("window.zig").Win;
const Allocator = std.mem.Allocator;

pub const Item = os.MenuItem;
pub const Context = app.prefs.MenuContext;
const QueryTask = os.Task(os.R(os.MenuResult), Explorer);
const InvokeTask = os.Task(os.R([]const u8), Explorer);

pub const State = enum { idle, loading, ready, failed };

/// One window's shell menu session.
pub const Menu = struct {
    gpa: Allocator,
    arena: std.heap.ArenaAllocator,
    state: State = .idle,
    session: u64 = 0,
    items: []const Item = &.{},
    err: []const u8 = "",
    seq: u64 = 0,
    context: Context = .file,
    paths: []const []const u8 = &.{},
    background: bool = false,
    /// A pinned row clicked before the query answered: invoked on answer.
    pending_key: ?[]const u8 = null,
    /// Which of the window's menus the session is for (the view's tag).
    owner: u32 = 0,

    pub fn init(gpa: Allocator) Menu {
        return .{ .gpa = gpa, .arena = .init(gpa) };
    }

    pub fn deinit(m: *Menu, ex: *Explorer) void {
        if (m.session != 0) ex.os.releaseMenu(ex.os.ctx, m.session);
        m.arena.deinit();
    }

    pub fn loading(m: *const Menu) bool {
        return m.state == .loading;
    }
};

/// The rows of a pinned verb while the query runs (its saved label).
pub fn placeholder(v: app.prefs.PinnedVerb) Item {
    return .{ .key = v.key, .id = 0, .label = v.label, .shortcut = if (v.shortcut.len > 0) v.shortcut else null, .enabled = true };
}

/// The context of a menu over `paths` (one folder: dir; blank: background).
pub fn contextOf(background: bool, first_is_dir: bool) Context {
    if (background) return .background;
    return if (first_is_dir) .dir else .file;
}

/// The menu opened: queries the shell's rows for `paths`.
pub fn open(w: *Win, paths: []const []const u8, background: bool, context: Context) void {
    const ex = w.ex;
    const m = &w.shell_menu;
    release(w);
    m.seq +%= 1;
    _ = m.arena.reset(.retain_capacity);
    m.items = &.{};
    m.err = "";
    m.pending_key = null;
    m.context = context;
    m.background = background;
    m.paths = app.strings.dupeList(m.arena.allocator(), paths) catch &.{};
    var real = m.paths.len > 0;
    for (m.paths) |p| if (app.paths.isNonDirectoryPath(p) or app.paths.isArchiveView(p)) {
        real = false;
    };
    if (!real) {
        m.state = .ready;
        return;
    }
    m.state = .loading;
    const t = QueryTask.create(ex, queryWork, queryDone) catch {
        m.state = .failed;
        return;
    };
    t.serial = w.serial;
    t.seq = m.seq;
    t.flag = background;
    t.paths = app.strings.dupeList(t.a(), paths) catch return t.discard();
    t.submit();
}

/// The menu closed without a choice: the session goes.
pub fn close(w: *Win) void {
    const m = &w.shell_menu;
    if (m.state == .idle) return;
    m.seq +%= 1;
    release(w);
    if (m.pending_key == null) m.state = .idle;
}

fn release(w: *Win) void {
    const m = &w.shell_menu;
    if (m.session != 0) w.ex.os.releaseMenu(w.ex.os.ctx, m.session);
    m.session = 0;
}

fn queryWork(t: *QueryTask) anyerror!os.R(os.MenuResult) {
    const ex = t.ex;
    return ex.os.queryMenu(ex.os.ctx, t.a(), ex.io, t.paths, t.flag);
}

fn queryDone(t: *QueryTask, r: anyerror!os.R(os.MenuResult)) void {
    const ex = t.ex;
    const w = ex.winBySerial(t.serial);
    const res = r catch |e| os.R(os.MenuResult){ .err = @errorName(e) };
    const sid: u64 = if (res == .ok) res.ok.session_id else 0;
    const win = w orelse {
        if (sid != 0) ex.os.releaseMenu(ex.os.ctx, sid);
        return;
    };
    const m = &win.shell_menu;
    if (m.pending_key) |key| {
        m.pending_key = null;
        m.state = .idle;
        if (res == .ok) for (res.ok.items) |it| if (!it.separator and it.id > 0 and std.mem.eql(u8, it.key, key)) {
            return startInvoke(win, sid, it.id);
        };
        if (sid != 0) ex.os.releaseMenu(ex.os.ctx, sid);
        return;
    }
    if (t.seq != m.seq or m.state != .loading) {
        if (sid != 0) ex.os.releaseMenu(ex.os.ctx, sid);
        return;
    }
    switch (res) {
        .err => |e| {
            m.state = .failed;
            m.err = m.arena.allocator().dupe(u8, e) catch "";
        },
        .ok => |ok| {
            m.session = sid;
            m.items = dupeItems(m.arena.allocator(), ok.items) catch &.{};
            m.state = .ready;
            syncPinned(ex, m.items, m.context);
        },
    }
    ex.redraw();
}

fn dupeItems(a: Allocator, items: []const Item) ![]const Item {
    const out = try a.alloc(Item, items.len);
    for (items, out) |it, *o| {
        o.* = it;
        o.key = try a.dupe(u8, it.key);
        o.label = try a.dupe(u8, it.label);
        o.verb = try a.dupe(u8, it.verb);
        o.shortcut = if (it.shortcut) |s| try a.dupe(u8, s) else null;
        o.icon = if (it.icon) |im| .{ .width = im.width, .height = im.height, .rgba = try a.dupe(u8, im.rgba) } else null;
        o.children = try dupeItems(a, it.children);
    }
    return out;
}

fn syncPinned(ex: *Explorer, items: []const Item, context: Context) void {
    if (ex.prefs.pinned_verbs.items.len == 0) return;
    var arena: std.heap.ArenaAllocator = .init(ex.gpa);
    defer arena.deinit();
    var live: std.ArrayList(app.prefs.PinnedVerb) = .empty;
    for (items) |it| if (!it.separator and it.key.len > 0) live.append(arena.allocator(), .{ .key = it.key, .label = it.label, .shortcut = it.shortcut orelse "", .has_submenu = it.children.len > 0 }) catch return;
    ex.prefs.syncPinnedVerbs(live.items, context) catch {};
}

/// The pinned verbs to show in the main menu: live rows, or placeholders
/// while loading (not for contexts the verb was missing from). In `a`.
pub fn pinnedRows(a: Allocator, ex: *Explorer, m: *const Menu) []const Item {
    var out: std.ArrayList(Item) = .empty;
    for (ex.prefs.pinned_verbs.items) |v| {
        const live = for (m.items) |it| {
            if (!it.separator and std.mem.eql(u8, it.key, v.key)) break it;
        } else null;
        if (live) |it| {
            out.append(a, it) catch {};
        } else if (m.state == .loading and !v.absent.contains(m.context)) {
            out.append(a, placeholder(v)) catch {};
        }
    }
    return out.items;
}

/// Packaged commands (Windows 11's own menu) not pinned: also main menu rows.
pub fn packagedRows(a: Allocator, ex: *Explorer, m: *const Menu) []const Item {
    var out: std.ArrayList(Item) = .empty;
    for (m.items) |it| if (!it.separator and it.source == .packaged and !ex.prefs.isVerbPinned(it.key)) out.append(a, it) catch {};
    return out.items;
}

/// The classic rows for "More options" (separators tidied). In `a`.
pub fn classicRows(a: Allocator, m: *const Menu) []const Item {
    var out: std.ArrayList(Item) = .empty;
    for (m.items) |it| {
        if (!it.separator and it.source == .packaged) continue;
        if (it.separator and (out.items.len == 0 or out.items[out.items.len - 1].separator)) continue;
        out.append(a, it) catch {};
    }
    while (out.items.len > 0 and out.items[out.items.len - 1].separator) _ = out.pop();
    return out.items;
}

/// A row was chosen.
pub fn invoke(w: *Win, item: Item) void {
    const m = &w.shell_menu;
    if (item.id == 0 and item.key.len > 0 and m.state == .loading) {
        m.pending_key = m.arena.allocator().dupe(u8, item.key) catch null;
        return;
    }
    if (item.id == 0 or m.session == 0) return;
    const sid = m.session;
    m.session = 0;
    m.state = .idle;
    startInvoke(w, sid, item.id);
}

fn startInvoke(w: *Win, sid: u64, id: u32) void {
    const t = InvokeTask.create(w.ex, invokeWork, outcome) catch return;
    t.serial = w.serial;
    t.seq = sid;
    t.path = t.a().dupe(u8, std.mem.asBytes(&id)) catch return t.discard();
    t.submit();
}

fn invokeWork(t: *InvokeTask) anyerror!os.R([]const u8) {
    const ex = t.ex;
    const id = std.mem.bytesToValue(u32, t.path[0..4]);
    return ex.os.invokeMenu(ex.os.ctx, t.a(), t.seq, id);
}

/// Shift+right-click / Shift+F10 / "Show native Windows menu".
pub fn showNative(w: *Win, paths: []const []const u8, background: bool) void {
    if (paths.len == 0) return;
    close(w);
    const t = InvokeTask.create(w.ex, nativeWork, outcome) catch return;
    t.serial = w.serial;
    t.flag = background;
    t.paths = app.strings.dupeList(t.a(), paths) catch return t.discard();
    t.submit();
}

fn nativeWork(t: *InvokeTask) anyerror!os.R([]const u8) {
    const ex = t.ex;
    return ex.os.showNativeMenu(ex.os.ctx, t.a(), t.paths, t.flag);
}

/// "rename" renames inline; "invoked:…" may have changed the folder.
fn outcome(t: *InvokeTask, r: anyerror!os.R([]const u8)) void {
    const ex = t.ex;
    const w = ex.winBySerial(t.serial) orelse return;
    const res = r catch |e| return ex.toast(w, @errorName(e), .@"error");
    switch (res) {
        .err => |m| ex.toast(w, m, .@"error"),
        .ok => |o| {
            if (std.mem.eql(u8, o, "rename")) {
                @import("actions_extra.zig").rename(w);
            } else if (std.mem.startsWith(u8, o, "invoked:")) {
                ex.refreshAll();
            }
        },
    }
}

/// The "pin to main menu" toggle of a row.
pub fn togglePin(w: *Win, item: Item) void {
    w.ex.prefs.togglePinnedVerb(item.key, item.label, "", item.shortcut orelse "", item.children.len > 0) catch {};
    w.ex.saveNow();
    w.ex.redraw();
}

test "rows: pinned placeholders while loading, packaged and classic parts" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var m: Menu = .{ .gpa = t.allocator, .arena = .init(t.allocator) };
    defer m.arena.deinit();
    m.items = &.{
        .{ .key = "verb:a", .id = 1, .label = "A", .enabled = true },
        .{ .separator = true },
        .{ .separator = true },
        .{ .key = "pkg:x", .id = 0x10000, .label = "Code", .enabled = true, .source = .packaged },
        .{ .key = "verb:b", .id = 2, .label = "B", .enabled = true },
        .{ .separator = true },
    };
    const classic = classicRows(a, &m);
    try t.expectEqual(@as(usize, 3), classic.len);
    try t.expect(classic[1].separator);
    try t.expectEqualStrings("B", classic[2].label);
    try t.expectEqual(Context.background, contextOf(true, false));
    try t.expectEqualStrings("Pin", placeholder(.{ .key = "k", .label = "Pin" }).label);
}
