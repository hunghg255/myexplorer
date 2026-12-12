//! Tab session save/restore (`explorer.session.v1`, VeloFiles `tabsSession.ts`).
//! JSON: {"activeIndex":n,"tabs":[{"pinned","dualPane","activePane","leftPath","rightPath"}]}.
//! Restore runs in two steps so the stat call can go anywhere: `plan` (pure)
//! lists the real paths to check, `commit` swaps the tabs in.
const std = @import("std");
const types = @import("../core/fs/types.zig");
const paths = @import("paths.zig");
const persist = @import("persist.zig");
const tabs_mod = @import("tabs.zig");
const pane_mod = @import("pane.zig");
const TabsStore = tabs_mod.TabsStore;
const Allocator = std.mem.Allocator;

pub const max_restored_tabs = 24;

/// The session JSON of `s`, or null when no tab is worth saving (all transient).
pub fn buildPayload(gpa: Allocator, s: *const TabsStore) !?[]u8 {
    var o: persist.Out = undefined;
    o.init(gpa);
    defer o.deinit();
    var kept: usize = 0;
    var active_index: usize = 0;
    try o.w.beginObject();
    try o.w.objectField("tabs");
    try o.w.beginArray();
    for (s.tabs.items) |*t| {
        if (paths.isTransientPath(t.activePath())) continue;
        if (t.id == s.active_tab_id) active_index = kept;
        kept += 1;
        try o.w.beginObject();
        try o.kv("pinned", t.pinned);
        try o.kv("dualPane", t.dual_pane);
        try o.kv("activePane", @tagName(t.active_pane));
        try o.kv("leftPath", keepable(t.left.path));
        try o.kv("rightPath", keepable(t.right.path));
        try o.w.endObject();
    }
    try o.w.endArray();
    try o.kv("activeIndex", active_index);
    try o.w.endObject();
    if (kept == 0) return null;
    return try o.finish();
}

fn keepable(p: []const u8) []const u8 {
    return if (paths.isTransientPath(p)) paths.home_view else p;
}

/// What the caller does with the session key now.
pub const Write = union(enum) {
    /// Nothing to save (every tab transient): leave the key alone.
    skip,
    /// `restoreTabsOnStartup` is off: delete the key.
    remove,
    /// Save this text (caller frees).
    text: []u8,
};

/// The write for the debounced save (`sessionSaveDue`) and for `flush`.
pub fn pendingWrite(gpa: Allocator, s: *const TabsStore) !Write {
    if (!s.env.prefs.restore_tabs_on_startup) return .remove;
    return if (try buildPayload(gpa, s)) |t| .{ .text = t } else .skip;
}

/// On window close / quit: the write to do, or null when nothing changed.
pub fn flush(gpa: Allocator, s: *TabsStore) !?Write {
    s.session_pending = false;
    s.session_pending_since = null;
    if (!s.is_primary) return null;
    if (!s.user_mutated and s.env.prefs.restore_tabs_on_startup) return null;
    return try pendingWrite(gpa, s);
}

pub const SavedTab = struct {
    pinned: bool,
    dual_pane: bool,
    active_pane: pane_mod.PaneId,
    left: ?[]const u8,
    right: ?[]const u8,
};

/// A parsed session; everything lives in `arena`.
pub const Plan = struct {
    arena: std.heap.ArenaAllocator,
    tabs: []SavedTab,
    active_index: usize,
    /// Real folders to stat before `commit`.
    real_paths: []const []const u8,

    pub fn deinit(p: *Plan) void {
        p.arena.deinit();
    }
};

fn usable(v: ?std.json.Value) ?[]const u8 {
    const s = persist.asStr(v) orelse return null;
    return if (std.mem.trim(u8, s, " \t\r\n").len == 0) null else s;
}

/// Parses saved text. Null when it holds no tabs or restoring does not apply
/// (not the primary window, the user already changed tabs, pref off).
pub fn plan(gpa: Allocator, s: *const TabsStore, text: []const u8) !?Plan {
    if (!s.is_primary or s.user_mutated or !s.env.prefs.restore_tabs_on_startup) return null;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    const root = persist.parse(a, text) orelse return cancel(&arena);
    const list = persist.asArray(persist.field(root, "tabs")) orelse return cancel(&arena);
    if (list.len == 0) return cancel(&arena);
    const n = @min(list.len, max_restored_tabs);
    const out = try a.alloc(SavedTab, n);
    var real: std.ArrayList([]const u8) = .empty;
    for (list[0..n], out) |snap, *o| {
        const dual = persist.asBool(persist.field(snap, "dualPane")) orelse false;
        const right_side = std.mem.eql(u8, persist.asStr(persist.field(snap, "activePane")) orelse "", "right");
        o.* = .{
            .pinned = persist.asBool(persist.field(snap, "pinned")) orelse false,
            .dual_pane = dual,
            .active_pane = if (dual and right_side) .right else .left,
            .left = try dupeOpt(a, usable(persist.field(snap, "leftPath"))),
            .right = if (dual) try dupeOpt(a, usable(persist.field(snap, "rightPath"))) else null,
        };
        for ([_]?[]const u8{ o.left, o.right }) |maybe| if (maybe) |p| {
            if (!paths.isNonDirectoryPath(p) and !containsKey(real.items, p)) try real.append(a, p);
        };
    }
    var idx: usize = 0;
    if (persist.asNum(persist.field(root, "activeIndex"))) |f| {
        const fl = @floor(f);
        idx = if (fl <= 0) 0 else if (fl >= @as(f64, @floatFromInt(n - 1))) n - 1 else @intFromFloat(fl);
    }
    return .{ .arena = arena, .tabs = out, .active_index = idx, .real_paths = try real.toOwnedSlice(a) };
}

fn cancel(arena: *std.heap.ArenaAllocator) ?Plan {
    arena.deinit();
    return null;
}

fn dupeOpt(a: Allocator, s: ?[]const u8) !?[]const u8 {
    return if (s) |x| try a.dupe(u8, x) else null;
}

fn containsKey(list: []const []const u8, p: []const u8) bool {
    for (list) |x| if (std.ascii.eqlIgnoreCase(x, p)) return true;
    return false;
}

fn resolve(p: ?[]const u8, valid: []const types.FileEntry) []const u8 {
    const raw = p orelse return paths.home_view;
    if (paths.isTransientPath(raw)) return paths.home_view;
    if (paths.isNonDirectoryPath(raw)) return raw;
    for (valid) |e| if (e.is_dir and std.ascii.eqlIgnoreCase(e.path, raw)) return raw;
    return paths.home_view;
}

/// Replaces the tabs with the plan. `stat` is the stat result of `real_paths`
/// (missing folders open Home). False when the user changed tabs meanwhile.
pub fn commit(s: *TabsStore, p: *const Plan, stat: []const types.FileEntry) !bool {
    if (s.user_mutated or !s.env.prefs.restore_tabs_on_startup or p.tabs.len == 0) return false;
    const gpa = s.env.gpa;
    var fresh: std.ArrayList(tabs_mod.Tab) = .empty;
    errdefer {
        for (fresh.items) |*t| t.deinit(gpa);
        fresh.deinit(gpa);
    }
    try fresh.ensureTotalCapacity(gpa, p.tabs.len);
    for (p.tabs) |saved| {
        var left = try pane_mod.Pane.init(gpa, resolve(saved.left, stat), null);
        errdefer left.deinit(gpa);
        const right_path = if (saved.dual_pane) resolve(saved.right, stat) else s.env.backend.homeDir();
        const right = try pane_mod.Pane.init(gpa, right_path, null);
        fresh.appendAssumeCapacity(.{ .id = tabs_mod.nextTabId(), .pinned = saved.pinned, .dual_pane = saved.dual_pane, .active_pane = saved.active_pane, .left = left, .right = right });
    }
    for (s.tabs.items) |*t| t.deinit(gpa);
    s.tabs.deinit(gpa);
    s.tabs = fresh;
    s.active_tab_id = s.tabs.items[p.active_index].id;
    s.editing_path = false;
    for (&s.views) |*v| {
        v.deinit(gpa);
        v.* = .{};
    }
    s.changed();
    return true;
}

/// `plan` + stat through the backend (blocking) + `commit`.
pub fn restoreBlocking(s: *TabsStore, text: []const u8) !bool {
    const gpa = s.env.gpa;
    var p = (try plan(gpa, s, text)) orelse return false;
    defer p.deinit();
    if (p.real_paths.len == 0) return commit(s, &p, &.{});
    var stat = s.env.backend.statEntries(gpa, p.real_paths) catch return commit(s, &p, &.{});
    defer stat.deinit();
    return commit(s, &p, stat.entries);
}

test {
    _ = @import("session_test.zig");
}
