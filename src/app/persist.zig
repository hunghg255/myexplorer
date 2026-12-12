//! Persistence: one JSON file per VeloFiles Storage key (`explorer.prefs.v1.json`,
//! ...) in the config dir. Loading is tolerant: unknown or invalid fields
//! are ignored, a broken file loads nothing. This file: the key/value store
//! and prefs + folder layouts; persist_more.zig: session, tags, MRU, updater.
const std = @import("std");
const prefs_mod = @import("prefs.zig");
const layouts_mod = @import("folder_layouts.zig");
const str = @import("strings.zig");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub const keys = struct {
    pub const prefs = "explorer.prefs.v1";
    pub const folder_layouts = "explorer.folderLayouts.v1";
    pub const session = "explorer.session.v1";
    pub const tags = "explorer.tags.v1";
    pub const mru = "explorer.quicksearch.mru.v1";
    pub const last_seen_version = "explorer.updater.lastSeenVersion.v1";
    pub const pending_release_notes = "explorer.updater.pendingReleaseNotes.v1";
};

/// Files under the config dir (the caller opens it and keeps it open).
pub const Store = struct {
    io: std.Io,
    dir: std.Io.Dir,

    fn fileName(buf: []u8, key: []const u8) []const u8 {
        return std.fmt.bufPrint(buf, "{s}.json", .{key}) catch unreachable;
    }

    /// The saved text of `key`, null when missing. Caller frees.
    pub fn read(s: Store, gpa: Allocator, key: []const u8) !?[]u8 {
        var buf: [128]u8 = undefined;
        return s.dir.readFileAlloc(s.io, fileName(&buf, key), gpa, .limited(16 << 20)) catch |err| switch (err) {
            error.FileNotFound => null,
            else => err,
        };
    }

    /// Writes through a temp file and a rename, so a crash never leaves half a file.
    pub fn write(s: Store, key: []const u8, data: []const u8) !void {
        var buf: [128]u8 = undefined;
        var tmp_buf: [140]u8 = undefined;
        const name = fileName(&buf, key);
        const tmp = std.fmt.bufPrint(&tmp_buf, "{s}.tmp", .{name}) catch unreachable;
        try s.dir.writeFile(s.io, .{ .sub_path = tmp, .data = data });
        try s.dir.rename(tmp, s.dir, name, s.io);
    }

    pub fn remove(s: Store, key: []const u8) !void {
        var buf: [128]u8 = undefined;
        s.dir.deleteFile(s.io, fileName(&buf, key)) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
    }
};

// JSON reading helpers (tolerant).

pub fn parse(arena: Allocator, text: []const u8) ?Value {
    return std.json.parseFromSliceLeaky(Value, arena, text, .{}) catch null;
}

pub fn field(obj: Value, key: []const u8) ?Value {
    if (obj != .object) return null;
    return obj.object.get(key);
}

pub fn asBool(v: ?Value) ?bool {
    const x = v orelse return null;
    return if (x == .bool) x.bool else null;
}

pub fn asNum(v: ?Value) ?f64 {
    const x = v orelse return null;
    return switch (x) {
        .integer => |i| @floatFromInt(i),
        .float => |f| if (std.math.isFinite(f)) f else null,
        else => null,
    };
}

pub fn asStr(v: ?Value) ?[]const u8 {
    const x = v orelse return null;
    return if (x == .string) x.string else null;
}

pub fn asEnum(comptime E: type, v: ?Value) ?E {
    return std.meta.stringToEnum(E, asStr(v) orelse return null);
}

pub fn asArray(v: ?Value) ?[]const Value {
    const x = v orelse return null;
    return if (x == .array) x.array.items else null;
}

/// A JSON writer into memory: `begin`, write with `w`, then `finish`.
pub const Out = struct {
    aw: std.Io.Writer.Allocating,
    w: std.json.Stringify,

    pub fn init(o: *Out, gpa: Allocator) void {
        o.aw = .init(gpa);
        o.w = .{ .writer = &o.aw.writer };
    }

    pub fn finish(o: *Out) ![]u8 {
        return o.aw.toOwnedSlice();
    }

    pub fn deinit(o: *Out) void {
        o.aw.deinit();
    }

    pub fn kv(o: *Out, key: []const u8, v: anytype) !void {
        try o.w.objectField(key);
        try o.w.write(v);
    }
};

const Rule = enum { plain, sidebar_width, details_width, font_family, font_size, depth, git_timeout, git_children, git_workers, git_path };
const Entry = struct { []const u8, []const u8, Rule };

/// Zig field, JSON key, load rule.
const scalars = [_]Entry{
    .{ "show_hidden", "showHidden", .plain },
    .{ "show_file_extensions", "showFileExtensions", .plain },
    .{ "compact_view", "compactView", .plain },
    .{ "icon_style", "iconStyle", .plain },
    .{ "sidebar_open", "sidebarOpen", .plain },
    .{ "sidebar_width", "sidebarWidth", .sidebar_width },
    .{ "details_width", "detailsWidth", .details_width },
    .{ "theme", "theme", .plain },
    .{ "accent", "accentColor", .plain },
    .{ "language", "language", .plain },
    .{ "font_family", "fontFamily", .font_family },
    .{ "font_size", "fontSize", .font_size },
    .{ "window_backdrop", "windowBackdrop", .plain },
    .{ "quick_search_enabled", "quickSearchEnabled", .plain },
    .{ "global_hotkey_enabled", "globalHotkeyEnabled", .plain },
    .{ "global_hotkey_combo", "globalHotkeyCombo", .plain },
    .{ "floating_launcher", "floatingLauncher", .plain },
    .{ "minimize_to_tray", "minimizeToTray", .plain },
    .{ "single_window_mode", "singleWindowMode", .plain },
    .{ "default_open_location", "defaultOpenLocation", .plain },
    .{ "restore_tabs_on_startup", "restoreTabsOnStartup", .plain },
    .{ "auto_download_updates", "autoDownloadUpdates", .plain },
    .{ "file_tags_enabled", "fileTagsEnabled", .plain },
    .{ "auto_calculate_folder_sizes", "autoCalculateFolderSizes", .plain },
    .{ "disk_tree_enabled", "diskTreeEnabled", .plain },
    .{ "disk_tree_metric", "diskTreeMetric", .plain },
    .{ "disk_tree_sort", "diskTreeSort", .plain },
    .{ "disk_tree_show_hidden", "diskTreeShowHidden", .plain },
    .{ "disk_tree_apparent_size", "diskTreeApparentSize", .plain },
    .{ "disk_tree_depth", "diskTreeDepth", .depth },
    .{ "disk_tree_worker_preset", "diskTreeWorkerPreset", .plain },
    .{ "git_status_enabled", "gitStatusEnabled", .plain },
    .{ "git_live_watch_enabled", "gitLiveWatchEnabled", .plain },
    .{ "git_executable_path", "gitExecutablePath", .git_path },
    .{ "git_show_clean_badge", "gitShowCleanBadge", .plain },
    .{ "git_show_ignored_badge", "gitShowIgnoredBadge", .plain },
    .{ "git_show_status_bar_branch", "gitShowStatusBarBranch", .plain },
    .{ "git_scan_child_repos", "gitScanChildRepos", .plain },
    .{ "git_local_drives_only", "gitLocalDrivesOnly", .plain },
    .{ "git_timeout_secs", "gitTimeoutSecs", .git_timeout },
    .{ "git_max_child_repos", "gitMaxChildRepos", .git_children },
    .{ "git_max_concurrency", "gitMaxConcurrency", .git_workers },
};

fn writeFavs(o: *Out, key: []const u8, list: []const prefs_mod.Favorite) !void {
    try o.w.objectField(key);
    try o.w.beginArray();
    for (list) |f| {
        try o.w.beginObject();
        if (f.id) |id| try o.kv("id", @tagName(id));
        try o.kv("path", f.path);
        try o.kv("label", f.label);
        try o.w.endObject();
    }
    try o.w.endArray();
}

/// The `explorer.prefs.v1` JSON of `p`.
pub fn savePrefs(gpa: Allocator, p: *const prefs_mod.Prefs) ![]u8 {
    var o: Out = undefined;
    o.init(gpa);
    defer o.deinit();
    try o.w.beginObject();
    inline for (scalars) |e| {
        const v = @field(p, e[0]);
        switch (@typeInfo(@TypeOf(v))) {
            .@"enum" => try o.kv(e[1], @tagName(v)),
            else => try o.kv(e[1], v),
        }
    }
    try writeFavs(&o, "quickGrid", p.quick_grid.items);
    try writeFavs(&o, "favorites", p.favorites.items);
    try o.w.objectField("pinnedShellVerbs");
    try o.w.beginArray();
    for (p.pinned_verbs.items) |vb| {
        try o.w.beginObject();
        try o.kv("key", vb.key);
        try o.kv("label", vb.label);
        if (vb.icon_uri.len > 0) try o.kv("iconUri", vb.icon_uri);
        if (vb.shortcut.len > 0) try o.kv("shortcut", vb.shortcut);
        if (vb.has_submenu) try o.kv("hasSubmenu", true);
        if (vb.absent.count() > 0) {
            try o.w.objectField("absentContexts");
            try o.w.beginArray();
            var it = vb.absent.iterator();
            while (it.next()) |c| try o.w.write(@tagName(c));
            try o.w.endArray();
        }
        try o.w.endObject();
    }
    try o.w.endArray();
    try o.w.objectField("detailsColumns");
    try o.w.beginObject();
    inline for (.{ "name", "modified", "kind", "size" }) |c| try o.kv(c, @field(p.details_columns, c));
    try o.w.endObject();
    try o.w.endObject();
    return o.finish();
}

fn loadFavs(gpa: Allocator, list: *std.ArrayList(prefs_mod.Favorite), arr: []const Value) !void {
    prefs_mod.clearFavs(gpa, list);
    for (arr) |item| {
        const path = asStr(field(item, "path")) orelse continue;
        const label = asStr(field(item, "label")) orelse continue;
        if (path.len == 0 or label.len == 0) continue;
        const id = asEnum(@import("../core/fs/types.zig").QuickAccessId, field(item, "id"));
        try list.append(gpa, try prefs_mod.dupeFav(gpa, .{ .id = id, .path = path, .label = label }));
    }
}

/// Applies a saved `explorer.prefs.v1` text to `p` (invalid fields ignored).
pub fn loadPrefs(p: *prefs_mod.Prefs, text: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(p.gpa);
    defer arena.deinit();
    const root = parse(arena.allocator(), text) orelse return;
    if (root != .object) return;
    inline for (scalars) |e| if (field(root, e[1])) |v| {
        const T = @TypeOf(@field(p, e[0]));
        switch (e[2]) {
            .plain => switch (@typeInfo(T)) {
                .bool => if (asBool(v)) |b| {
                    @field(p, e[0]) = b;
                },
                .@"enum" => if (asEnum(T, v)) |x| {
                    @field(p, e[0]) = x;
                },
                else => unreachable,
            },
            .sidebar_width, .details_width => if (asNum(v)) |n| {
                const lo: f64, const hi: f64 = if (e[2] == .sidebar_width) .{ 180, 360 } else .{ 200, 420 };
                if (n >= lo and n <= hi) @field(p, e[0]) = @floatCast(n);
            },
            .font_family => if (asStr(v)) |s| if (str.trim(s).len > 0) try str.set(p.gpa, &p.font_family, str.trim(s)),
            .font_size => if (asNum(v)) |n| {
                p.font_size = prefs_mod.clampFontSize(n);
            },
            .depth => if (asNum(v)) |n| if (n >= 1 and n <= 3) {
                p.disk_tree_depth = @intFromFloat(@round(n));
            },
            .git_timeout => if (asNum(v)) |n| p.setGitTimeoutSecs(n),
            .git_children => if (asNum(v)) |n| p.setGitMaxChildRepos(n),
            .git_workers => if (asNum(v)) |n| p.setGitMaxConcurrency(n),
            .git_path => if (asStr(v)) |s| try str.set(p.gpa, &p.git_executable_path, str.trim(s)),
        }
    };
    // Legacy metric "age" = size metric sorted oldest first.
    if (asStr(field(root, "diskTreeMetric"))) |m| if (std.mem.eql(u8, m, "age")) {
        p.disk_tree_metric = .size;
        if (asEnum(prefs_mod.DiskTreeSort, field(root, "diskTreeSort")) == null) p.disk_tree_sort = .oldest;
    };
    if (asArray(field(root, "quickGrid"))) |a| try loadFavs(p.gpa, &p.quick_grid, a);
    if (asArray(field(root, "favorites"))) |a| try loadFavs(p.gpa, &p.favorites, a);
    if (asArray(field(root, "pinnedShellVerbs"))) |a| {
        prefs_mod.clearVerbs(p.gpa, &p.pinned_verbs);
        for (a) |item| {
            const key = asStr(field(item, "key")) orelse continue;
            const label = asStr(field(item, "label")) orelse continue;
            if (key.len == 0 or label.len == 0) continue;
            var vb: prefs_mod.PinnedVerb = .{ .key = key, .label = label, .icon_uri = asStr(field(item, "iconUri")) orelse "", .shortcut = asStr(field(item, "shortcut")) orelse "", .has_submenu = asBool(field(item, "hasSubmenu")) orelse false };
            if (asArray(field(item, "absentContexts"))) |cs| for (cs) |c| if (asEnum(prefs_mod.MenuContext, c)) |ctx| vb.absent.insert(ctx);
            try p.pinned_verbs.append(p.gpa, try prefs_mod.dupeVerb(p.gpa, vb));
        }
    }
    if (field(root, "detailsColumns")) |cols| if (cols == .object) {
        p.details_columns = .{};
        inline for (.{ "name", "modified", "kind", "size" }) |c| if (asNum(field(cols, c))) |n| {
            @field(p.details_columns, c) = prefs_mod.ColumnWidths.clamp(@field(prefs_mod.Column, c), @floatCast(n));
        };
    };
    p.version +%= 1;
    p.dirty = false;
}

/// The `explorer.folderLayouts.v1` JSON (oldest first).
pub fn saveLayouts(gpa: Allocator, f: *const layouts_mod.FolderLayouts) ![]u8 {
    var o: Out = undefined;
    o.init(gpa);
    defer o.deinit();
    try o.w.beginObject();
    for (f.map.keys(), f.map.values()) |k, l| {
        try o.w.objectField(k);
        try o.w.beginObject();
        if (l.view_mode) |x| try o.kv("viewMode", @tagName(x));
        if (l.grid_size) |x| try o.kv("gridSize", @tagName(x));
        if (l.sort_key) |x| try o.kv("sortKey", @tagName(x));
        if (l.sort_dir) |x| try o.kv("sortDir", @tagName(x));
        if (l.group_by) |x| try o.kv("groupBy", @tagName(x));
        try o.w.endObject();
    }
    try o.w.endObject();
    return o.finish();
}

pub fn loadLayouts(f: *layouts_mod.FolderLayouts, text: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(f.gpa);
    defer arena.deinit();
    const root = parse(arena.allocator(), text) orelse return;
    if (root != .object) return;
    var it = root.object.iterator();
    while (it.next()) |kv| {
        const v = kv.value_ptr.*;
        if (v != .object) continue;
        try f.load(kv.key_ptr.*, .{
            .view_mode = asEnum(layouts_mod.ViewMode, field(v, "viewMode")),
            .grid_size = asEnum(layouts_mod.GridSize, field(v, "gridSize")),
            .sort_key = asEnum(layouts_mod.SortKey, field(v, "sortKey")),
            .sort_dir = asEnum(layouts_mod.SortDir, field(v, "sortDir")),
            .group_by = asEnum(layouts_mod.GroupBy, field(v, "groupBy")),
        });
    }
}

test {
    _ = @import("persist_test.zig");
}
