//! User preferences (VeloFiles' prefs.ts, `explorer.prefs.v1`). Global, main
//! thread. Every change bumps `version` and sets `dirty`; the app saves
//! dirty prefs through persist.zig. Per-folder layouts are folder_layouts.zig.
const std = @import("std");
const types = @import("../core/fs/types.zig");
const str = @import("strings.zig");
const paths = @import("paths.zig");
const Allocator = std.mem.Allocator;

pub const IconStyle = enum { lucide, system };
pub const Theme = enum { system, light, dark, @"dark-gray" };
pub const Accent = enum { blue, purple, green, orange, rose, slate };
pub const Language = enum { system, en, @"zh-CN" };
pub const Backdrop = enum { none, window, sidebar };
pub const HotkeyCombo = enum { @"alt+space", @"ctrl+shift+space", @"ctrl+alt+space", @"alt+q" };
pub const OpenLocation = enum { home, desktop, downloads, documents, user };
pub const DiskTreeMetric = enum { size, files };
pub const DiskTreeSort = enum { metric, oldest, newest };
pub const WorkerPreset = enum { miser, balanced, aggressive, max };
pub const MenuContext = enum { file, dir, background };
pub const ShortcutZone = enum { grid, favorites };
pub const Column = enum { name, modified, kind, size };

pub const min_font_size = 12;
pub const max_font_size = 18;
pub const default_font_size = 14;
pub const font_size_presets = [_]u8{ 12, 13, 14, 15, 16, 18 };
pub const bundled_font = "bundled";

/// A sidebar shortcut. Strings are owned by `Prefs`.
pub const Favorite = struct { id: ?types.QuickAccessId = null, path: []const u8, label: []const u8 };

/// A pinned Windows shell context-menu verb. Strings are owned by `Prefs`.
pub const PinnedVerb = struct {
    key: []const u8,
    label: []const u8,
    icon_uri: []const u8 = "",
    shortcut: []const u8 = "",
    has_submenu: bool = false,
    absent: std.EnumSet(MenuContext) = .empty,
};

pub const ColumnWidths = struct {
    name: f32 = 280,
    modified: f32 = 128,
    kind: f32 = 112,
    size: f32 = 96,

    pub fn bounds(c: Column) [2]f32 {
        return switch (c) {
            .name => .{ 140, 800 },
            .modified => .{ 88, 280 },
            .kind => .{ 64, 260 },
            .size => .{ 64, 220 },
        };
    }

    pub fn clamp(c: Column, w: f32) f32 {
        const b = bounds(c);
        return std.math.clamp(@round(w), b[0], b[1]);
    }

    pub fn get(cw: ColumnWidths, c: Column) f32 {
        return switch (c) {
            inline else => |tag| @field(cw, @tagName(tag)),
        };
    }

    pub fn ptr(cw: *ColumnWidths, c: Column) *f32 {
        return switch (c) {
            inline else => |tag| &@field(cw, @tagName(tag)),
        };
    }
};

/// DiskTree worker threads for a preset on a machine with `cpus` threads.
pub fn diskTreeWorkers(preset: WorkerPreset, cpus: u32) u32 {
    const c = @max(1, cpus);
    return switch (preset) {
        .miser => if (c >= 4) @max(2, @min(4, c / 8)) else 1,
        .balanced => @max(2, @min(c, c / 4)),
        .aggressive => @max(2, @min(c, c / 2)),
        .max => c,
    };
}

pub fn clampFontSize(size: f64) u8 {
    if (!std.math.isFinite(size)) return default_font_size;
    return @intFromFloat(std.math.clamp(@round(size), min_font_size, max_font_size));
}

fn clampRound(comptime T: type, v: f64, lo: T, hi: T) T {
    return @intFromFloat(std.math.clamp(@round(v), @as(f64, @floatFromInt(lo)), @as(f64, @floatFromInt(hi))));
}

pub const Prefs = struct {
    gpa: Allocator,
    /// Bumped by every change (views and effects compare it).
    version: u32 = 0,
    /// Set by every persisted change; persist.zig clears it after saving.
    dirty: bool = false,

    show_hidden: bool = false,
    show_file_extensions: bool = true,
    compact_view: bool = false,
    icon_style: IconStyle = .system,
    sidebar_open: bool = true,
    sidebar_width: f32 = 224,
    details_width: f32 = 268,
    theme: Theme = .system,
    accent: Accent = .blue,
    language: Language = .system,
    font_family: []const u8,
    font_size: u8 = default_font_size,
    window_backdrop: Backdrop = .window,
    quick_grid: std.ArrayList(Favorite) = .empty,
    favorites: std.ArrayList(Favorite) = .empty,
    quick_search_enabled: bool = true,
    global_hotkey_enabled: bool = false,
    global_hotkey_combo: HotkeyCombo = .@"alt+space",
    floating_launcher: bool = true,
    minimize_to_tray: bool = false,
    single_window_mode: bool = false,
    default_open_location: OpenLocation = .home,
    restore_tabs_on_startup: bool = true,
    auto_download_updates: bool = true,
    file_tags_enabled: bool = true,
    auto_calculate_folder_sizes: bool = false,
    disk_tree_enabled: bool = false,
    disk_tree_metric: DiskTreeMetric = .size,
    disk_tree_sort: DiskTreeSort = .metric,
    disk_tree_show_hidden: bool = true,
    disk_tree_apparent_size: bool = false,
    disk_tree_depth: u8 = 2,
    disk_tree_worker_preset: WorkerPreset = .balanced,
    git_status_enabled: bool = true,
    git_live_watch_enabled: bool = true,
    git_executable_path: []const u8,
    git_show_clean_badge: bool = true,
    git_show_ignored_badge: bool = false,
    git_show_status_bar_branch: bool = true,
    git_scan_child_repos: bool = true,
    git_local_drives_only: bool = true,
    git_timeout_secs: u8 = 5,
    git_max_child_repos: u16 = 64,
    git_max_concurrency: u8 = 2,
    pinned_verbs: std.ArrayList(PinnedVerb) = .empty,
    details_columns: ColumnWidths = .{},

    // Session-only (not persisted).
    details_open: bool = false,
    launch_at_login: ?bool = null,
    launch_at_login_busy: bool = false,

    /// Defaults; `quick_access` seeds the quick grid (first 6 that are not home).
    pub fn init(gpa: Allocator, quick_access: []const types.QuickAccessItem) !Prefs {
        var p: Prefs = .{ .gpa = gpa, .font_family = try gpa.dupe(u8, bundled_font), .git_executable_path = try gpa.dupe(u8, "") };
        errdefer p.deinit();
        for (quick_access) |q| {
            if (q.id == .home) continue;
            if (p.quick_grid.items.len >= 6) break;
            try p.quick_grid.append(gpa, try dupeFav(gpa, .{ .id = q.id, .path = q.path, .label = q.label }));
        }
        return p;
    }

    pub fn deinit(p: *Prefs) void {
        p.gpa.free(p.font_family);
        p.gpa.free(p.git_executable_path);
        clearFavs(p.gpa, &p.quick_grid);
        p.quick_grid.deinit(p.gpa);
        clearFavs(p.gpa, &p.favorites);
        p.favorites.deinit(p.gpa);
        clearVerbs(p.gpa, &p.pinned_verbs);
        p.pinned_verbs.deinit(p.gpa);
    }

    /// Records a persisted change.
    pub fn changed(p: *Prefs) void {
        p.version +%= 1;
        p.dirty = true;
    }

    pub const Field = std.meta.FieldEnum(Prefs);

    /// Sets a plain (bool or enum) persisted field: `p.set(.show_hidden, true)`.
    pub fn set(p: *Prefs, comptime field: Field, value: @FieldType(Prefs, @tagName(field))) void {
        if (std.meta.eql(@field(p, @tagName(field)), value)) return;
        @field(p, @tagName(field)) = value;
        p.changed();
    }

    pub fn toggle(p: *Prefs, comptime field: Field) void {
        p.set(field, !@field(p, @tagName(field)));
    }

    /// Details pane open state: session-only, no save.
    pub fn toggleDetailsPane(p: *Prefs) void {
        p.details_open = !p.details_open;
        p.version +%= 1;
    }

    pub fn setSidebarWidth(p: *Prefs, w: f32) void {
        p.sidebar_width = w;
        p.changed();
    }
    pub fn setDetailsWidth(p: *Prefs, w: f32) void {
        p.details_width = w;
        p.changed();
    }
    pub fn setFontFamily(p: *Prefs, family: []const u8) !void {
        const t = str.trim(family);
        const norm = if (t.len == 0) bundled_font else t;
        if (std.mem.eql(u8, p.font_family, norm)) return;
        try str.set(p.gpa, &p.font_family, norm);
        p.changed();
    }
    pub fn setFontSize(p: *Prefs, size: f64) void {
        p.set(.font_size, clampFontSize(size));
    }
    pub fn resetTypography(p: *Prefs) !void {
        try str.set(p.gpa, &p.font_family, bundled_font);
        p.font_size = default_font_size;
        p.changed();
    }
    pub fn setDiskTreeDepth(p: *Prefs, depth: f64) void {
        p.set(.disk_tree_depth, clampRound(u8, depth, 1, 3));
    }
    pub fn setGitExecutablePath(p: *Prefs, path: []const u8) !void {
        try str.set(p.gpa, &p.git_executable_path, str.trim(path));
        p.changed();
    }
    pub fn setGitTimeoutSecs(p: *Prefs, v: f64) void {
        p.set(.git_timeout_secs, clampRound(u8, v, 1, 60));
    }
    pub fn setGitMaxChildRepos(p: *Prefs, v: f64) void {
        p.set(.git_max_child_repos, clampRound(u16, v, 8, 256));
    }
    pub fn setGitMaxConcurrency(p: *Prefs, v: f64) void {
        p.set(.git_max_concurrency, clampRound(u8, v, 1, 4));
    }

    pub fn setColumnWidth(p: *Prefs, c: Column, w: f32, persist: bool) void {
        const clamped = ColumnWidths.clamp(c, w);
        const slot = p.details_columns.ptr(c);
        if (slot.* == clamped) return;
        slot.* = clamped;
        p.version +%= 1;
        if (persist) p.dirty = true;
    }
    pub fn resetColumnWidth(p: *Prefs, c: Column) void {
        p.setColumnWidth(c, (ColumnWidths{}).get(c), true);
        p.dirty = true;
    }

    // Favorites and sidebar shortcuts.

    fn favIndex(list: []const Favorite, path: []const u8) ?usize {
        for (list, 0..) |f, i| if (favEql(f.path, path)) return i;
        return null;
    }

    pub fn isFavorite(p: *const Prefs, path: []const u8) bool {
        return favIndex(p.favorites.items, path) != null;
    }

    /// Adds or removes `path` from Favorites; true when it is now a favorite.
    pub fn toggleFavorite(p: *Prefs, path: []const u8, label: ?[]const u8) !bool {
        if (favIndex(p.favorites.items, path)) |i| {
            freeFav(p.gpa, p.favorites.orderedRemove(i));
            p.changed();
            return false;
        }
        const l = if (label) |x| str.trim(x) else "";
        const title = if (l.len > 0) l else paths.folderTitle(path);
        try p.favorites.append(p.gpa, try dupeFav(p.gpa, .{ .path = path, .label = title }));
        p.changed();
        return true;
    }

    pub fn removeFavorite(p: *Prefs, path: []const u8) void {
        while (favIndex(p.favorites.items, path)) |i| freeFav(p.gpa, p.favorites.orderedRemove(i));
        p.changed();
    }

    /// Appends folders (from Windows Quick Access) that are not already shortcuts;
    /// returns how many were added. `standard` are the standard quick access paths.
    pub fn importQuickAccess(p: *Prefs, items: []const Favorite, standard: []const types.QuickAccessItem) !usize {
        var added: usize = 0;
        outer: for (items) |it| {
            for (standard) |s| if (favEql(s.path, it.path)) continue :outer;
            if (favIndex(p.quick_grid.items, it.path) != null or favIndex(p.favorites.items, it.path) != null) continue;
            try p.favorites.append(p.gpa, try dupeFav(p.gpa, .{ .path = it.path, .label = it.label }));
            added += 1;
        }
        if (added > 0) p.changed();
        return added;
    }

    fn zoneList(p: *Prefs, z: ShortcutZone) *std.ArrayList(Favorite) {
        return if (z == .grid) &p.quick_grid else &p.favorites;
    }

    /// Reorders within, or moves between, the quick grid and Favorites.
    pub fn moveSidebarShortcut(p: *Prefs, src_zone: ShortcutZone, src_path: []const u8, dst_zone: ShortcutZone, dst_index: usize) !void {
        const src = p.zoneList(src_zone);
        const si = favIndex(src.items, src_path) orelse return;
        if (src_zone == dst_zone) {
            const clamped = @min(dst_index, src.items.len - 1);
            if (clamped == si) return;
            const moved = src.orderedRemove(si);
            src.insertAssumeCapacity(clamped, moved);
        } else {
            const dst = p.zoneList(dst_zone);
            try dst.ensureUnusedCapacity(p.gpa, 1);
            const moved = src.orderedRemove(si);
            if (favIndex(dst.items, moved.path)) |di| freeFav(p.gpa, dst.orderedRemove(di));
            dst.insertAssumeCapacity(@min(dst_index, dst.items.len), moved);
        }
        p.changed();
    }

    // Pinned shell verbs.

    fn verbIndex(p: *const Prefs, key: []const u8) ?usize {
        for (p.pinned_verbs.items, 0..) |vb, i| if (std.mem.eql(u8, vb.key, key)) return i;
        return null;
    }

    pub fn isVerbPinned(p: *const Prefs, key: []const u8) bool {
        return key.len > 0 and p.verbIndex(key) != null;
    }

    pub fn togglePinnedVerb(p: *Prefs, key: []const u8, label: []const u8, icon_uri: []const u8, shortcut: []const u8, has_submenu: bool) !void {
        if (key.len == 0) return;
        if (p.verbIndex(key)) |i| {
            freeVerb(p.gpa, p.pinned_verbs.orderedRemove(i));
        } else {
            try p.pinned_verbs.append(p.gpa, try dupeVerb(p.gpa, .{ .key = key, .label = label, .icon_uri = icon_uri, .shortcut = shortcut, .has_submenu = has_submenu }));
        }
        p.changed();
    }

    /// Refreshes cached label/icon/shortcut/submenu from a live menu of `context`
    /// and marks verbs missing from it as absent there.
    pub fn syncPinnedVerbs(p: *Prefs, live: []const PinnedVerb, context: MenuContext) !void {
        var any = false;
        for (p.pinned_verbs.items) |*vb| {
            const hit: ?PinnedVerb = for (live) |l| {
                if (std.mem.eql(u8, l.key, vb.key)) break l;
            } else null;
            if (hit) |h| {
                const icon = if (h.icon_uri.len > 0) h.icon_uri else vb.icon_uri;
                if (!std.mem.eql(u8, vb.label, h.label) or !std.mem.eql(u8, vb.icon_uri, icon) or
                    !std.mem.eql(u8, vb.shortcut, h.shortcut) or vb.has_submenu != h.has_submenu or vb.absent.contains(context))
                {
                    const next = try dupeVerb(p.gpa, .{ .key = vb.key, .label = h.label, .icon_uri = icon, .shortcut = h.shortcut, .has_submenu = h.has_submenu, .absent = vb.absent });
                    freeVerb(p.gpa, vb.*);
                    vb.* = next;
                    vb.absent.remove(context);
                    any = true;
                }
            } else if (live.len > 0 and !vb.absent.contains(context)) {
                vb.absent.insert(context);
                any = true;
            }
        }
        if (any) p.changed();
    }

    /// Moves a verb one step; with `visible`, steps over hidden verbs.
    pub fn movePinnedVerb(p: *Prefs, key: []const u8, up: bool, visible: ?[]const []const u8) void {
        const idx = p.verbIndex(key) orelse return;
        var target: usize = undefined;
        if (visible) |vis| if (vis.len > 1) {
            const vi = for (vis, 0..) |k, i| {
                if (std.mem.eql(u8, k, key)) break i;
            } else return;
            if ((up and vi == 0) or (!up and vi + 1 >= vis.len)) return;
            target = p.verbIndex(vis[if (up) vi - 1 else vi + 1]) orelse return;
            return p.moveVerbTo(idx, target);
        };
        if ((up and idx == 0) or (!up and idx + 1 >= p.pinned_verbs.items.len)) return;
        target = if (up) idx - 1 else idx + 1;
        p.moveVerbTo(idx, target);
    }

    fn moveVerbTo(p: *Prefs, from: usize, to: usize) void {
        if (from == to) return;
        const item = p.pinned_verbs.orderedRemove(from);
        p.pinned_verbs.insertAssumeCapacity(to, item);
        p.changed();
    }

    pub fn reorderPinnedVerb(p: *Prefs, key: []const u8, to_index: usize, persist: bool) bool {
        const from = p.verbIndex(key) orelse return false;
        const to = @min(to_index, p.pinned_verbs.items.len - 1);
        if (to == from) return false;
        p.moveVerbTo(from, to);
        if (!persist) p.dirty = false;
        return true;
    }

    pub fn clearPinnedVerbs(p: *Prefs) void {
        if (p.pinned_verbs.items.len == 0) return;
        clearVerbs(p.gpa, &p.pinned_verbs);
        p.changed();
    }
};

fn favEql(a: []const u8, b: []const u8) bool {
    return str.eqlIgnoreCase(str.trimSeps(a), str.trimSeps(b));
}

pub fn dupeFav(gpa: Allocator, f: Favorite) !Favorite {
    const path = try gpa.dupe(u8, f.path);
    errdefer gpa.free(path);
    return .{ .id = f.id, .path = path, .label = try gpa.dupe(u8, f.label) };
}

pub fn freeFav(gpa: Allocator, f: Favorite) void {
    gpa.free(f.path);
    gpa.free(f.label);
}

pub fn clearFavs(gpa: Allocator, list: *std.ArrayList(Favorite)) void {
    for (list.items) |f| freeFav(gpa, f);
    list.clearRetainingCapacity();
}

pub fn dupeVerb(gpa: Allocator, vb: PinnedVerb) !PinnedVerb {
    var out = vb;
    out.key = try gpa.dupe(u8, vb.key);
    errdefer gpa.free(out.key);
    out.label = try gpa.dupe(u8, vb.label);
    errdefer gpa.free(out.label);
    out.icon_uri = try gpa.dupe(u8, vb.icon_uri);
    errdefer gpa.free(out.icon_uri);
    out.shortcut = try gpa.dupe(u8, vb.shortcut);
    return out;
}

pub fn freeVerb(gpa: Allocator, vb: PinnedVerb) void {
    gpa.free(vb.key);
    gpa.free(vb.label);
    gpa.free(vb.icon_uri);
    gpa.free(vb.shortcut);
}

pub fn clearVerbs(gpa: Allocator, list: *std.ArrayList(PinnedVerb)) void {
    for (list.items) |vb| freeVerb(gpa, vb);
    list.clearRetainingCapacity();
}

test {
    _ = @import("prefs_test.zig");
}
