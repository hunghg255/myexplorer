//! Quick Launcher state and ranking (VeloFiles `launcher.ts`). App and file
//! hits come from the quick-search index (not in this repo yet) through
//! `Inputs`; this file adds the calculator, `tag:` mode and favorites, scores,
//! sorts and keeps the top 50. MRU counts persist as
//! `explorer.quicksearch.mru.v1`: [{"path","count"}], top 120.
const std = @import("std");
const paths = @import("paths.zig");
const calc = @import("calc.zig");
const tags_mod = @import("tags.zig");
const prefs_mod = @import("prefs.zig");
const persist = @import("persist.zig");
const Allocator = std.mem.Allocator;

pub const max_results = 50;
pub const max_mru = 120;
pub const notice_ms = 3_000;
/// Debounce of the async file search after typing (0 after a scope change).
pub const query_debounce_ms = 15;

pub const Scope = enum {
    all,
    apps,
    files,

    pub fn next(s: Scope) Scope {
        return switch (s) {
            .all => .apps,
            .apps => .files,
            .files => .all,
        };
    }
};

pub const Kind = enum { calc, app, folder, file, favorite, tag_view };

/// A hit from the quick-search index.
pub const Hit = struct {
    kind: enum { app, folder, file },
    name: []const u8,
    path: []const u8,
    parent_dir: []const u8,
    extension: []const u8,
    score: i32,
};

pub const Item = struct {
    kind: Kind,
    title: []const u8,
    subtitle: []const u8 = "",
    path: []const u8 = "",
    parent_dir: []const u8 = "",
    extension: []const u8 = "",
    /// Tag view / tagged item colors.
    tags: []const tags_mod.Color = &.{},
    score: i32,
};

/// What activating an item asks the app to do.
pub const Action = union(enum) {
    copy_text: []const u8,
    launch_app: []const u8,
    navigate: []const u8,
    reveal: struct { parent: []const u8, path: []const u8 },
    open_external: []const u8,
    open_tag_view: tags_mod.Color,
    /// A tagged path: stat it, then navigate (folder) or open (file).
    open_tagged: struct { parent: []const u8, path: []const u8 },
};

/// `scoreSimpleText`: exact 950, prefix 820, substring 640 - min(3·index, 120),
/// all words 580, empty query 100, else -1. ASCII case-insensitive.
pub fn scoreText(hay: []const u8, query: []const u8) i32 {
    const q = std.mem.trim(u8, query, " \t\r\n");
    if (q.len == 0) return 100;
    if (std.ascii.eqlIgnoreCase(hay, q)) return 950;
    if (std.ascii.startsWithIgnoreCase(hay, q)) return 820;
    if (std.ascii.findIgnoreCase(hay, q)) |i| return 640 - @as(i32, @intCast(@min(i * 3, 120)));
    var it = std.mem.tokenizeAny(u8, q, " \t");
    var n: usize = 0;
    while (it.next()) |w| : (n += 1) if (std.ascii.findIgnoreCase(hay, w) == null) return -1;
    return if (n > 1) 580 else -1;
}

fn isSingleAsciiChar(s: []const u8) bool {
    return s.len == 1 and s[0] < 0x80;
}

/// Whether the async full-disk search runs for this query.
pub fn needsFileSearch(raw: []const u8, scope: Scope, tags_enabled: bool) bool {
    const q = std.mem.trim(u8, raw, " \t\r\n");
    if (q.len == 0 or q[0] == '=') return false;
    if (tags_enabled and std.ascii.startsWithIgnoreCase(q, "tag:")) return false;
    if (scope == .apps) return false;
    if (scope == .all and isSingleAsciiChar(q)) return false;
    return true;
}

/// While a newer search is pending: previous file hits that still match every word.
pub fn narrowHits(gpa: Allocator, hits: []const Hit, raw: []const u8) ![]Hit {
    var out: std.ArrayList(Hit) = .empty;
    errdefer out.deinit(gpa);
    hit: for (hits) |h| {
        if (h.kind == .app) continue;
        var it = std.mem.tokenizeAny(u8, raw, " \t");
        while (it.next()) |tok| {
            if (std.ascii.startsWithIgnoreCase(tok, "ext:") or std.mem.startsWith(u8, tok, "*.")) continue;
            if (std.ascii.findIgnoreCase(h.name, tok) == null and std.ascii.findIgnoreCase(h.path, tok) == null) continue :hit;
        }
        try out.append(gpa, h);
    }
    return out.toOwnedSlice(gpa);
}

pub const Inputs = struct {
    query: []const u8,
    scope: Scope,
    tags_enabled: bool = true,
    tags: ?*const tags_mod.Tags = null,
    /// Instant app hits (unless scope is files).
    apps: []const Hit = &.{},
    /// Async file/folder hits for this query (or narrowed older ones).
    files: []const Hit = &.{},
    favorites: []const prefs_mod.Favorite = &.{},
};

pub const Results = struct {
    arena: std.heap.ArenaAllocator,
    items: []Item,

    pub fn deinit(r: *Results) void {
        r.arena.deinit();
    }
};

fn lessByScore(_: void, a: Item, b: Item) bool {
    return a.score > b.score;
}

/// Ranks everything for the current query (top 50, best first).
pub fn results(gpa: Allocator, in: Inputs) !Results {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    var items: std.ArrayList(Item) = .empty;
    const trimmed = std.mem.trim(u8, in.query, " \t\r\n");

    if (in.tags_enabled and std.ascii.startsWithIgnoreCase(trimmed, "tag:")) {
        const after = std.mem.trim(u8, trimmed[4..], " \t");
        var it = std.mem.tokenizeAny(u8, after, " \t");
        const first = it.next() orelse "";
        var lower: [8]u8 = undefined;
        const exact: ?tags_mod.Color = if (first.len <= lower.len) std.meta.stringToEnum(tags_mod.Color, std.ascii.lowerString(&lower, first)) else null;
        const filter = if (exact != null) std.mem.trim(u8, it.rest(), " \t") else after;
        if (exact) |c| try items.append(a, .{ .kind = .tag_view, .title = c.label(), .path = tags_mod.viewPath(c), .tags = try a.dupe(tags_mod.Color, &.{c}), .score = 2000 });
        if (in.tags) |store| for (store.map.values()) |*rec| {
            if (exact) |c| if (!rec.tags.has(c)) continue;
            const name = paths.folderTitle(rec.path);
            var hay: std.ArrayList(u8) = .empty;
            try hay.print(a, "{s} {s}", .{ name, rec.path });
            for (rec.tags.slice()) |c| try hay.print(a, " {s}", .{@tagName(c)});
            const matched: i32 = if (filter.len > 0) scoreText(hay.items, filter) else 600;
            if (matched < 0) continue;
            const dot = std.mem.findScalarLast(u8, name, '.');
            const ext = if (dot) |d| (if (d > 0) try std.ascii.allocLowerString(a, name[d + 1 ..]) else "") else "";
            const parent = paths.parentDir(rec.path) orelse rec.path;
            try items.append(a, .{ .kind = if (ext.len > 0) .file else .folder, .title = try a.dupe(u8, name), .subtitle = try a.dupe(u8, parent), .path = try a.dupe(u8, rec.path), .parent_dir = try a.dupe(u8, parent), .extension = ext, .tags = try a.dupe(tags_mod.Color, rec.tags.slice()), .score = matched + 500 });
        };
        return finish(arena, &items);
    }

    if (in.scope != .files or (trimmed.len > 0 and trimmed[0] == '=')) {
        var buf: [64]u8 = undefined;
        if (calc.evalQuery(&buf, in.query)) |v| {
            const value = try a.dupe(u8, v);
            try items.append(a, .{ .kind = .calc, .title = try a.print("= {s}", .{value}), .path = value, .score = 100_000 });
        }
        if (in.scope != .files) for (in.apps) |h| try items.append(a, try fromHit(a, h));
    }
    for (in.files) |h| if (h.kind != .app) try items.append(a, try fromHit(a, h));

    if (in.scope == .all and std.mem.indexOf(u8, trimmed, "ext:") == null) {
        for (in.favorites) |f| {
            const dup = for (items.items) |it| {
                if (it.path.len > 0 and std.ascii.eqlIgnoreCase(it.path, f.path)) break true;
            } else false;
            if (dup) continue;
            const score: i32 = if (trimmed.len == 0) 180 else blk: {
                const hay = try a.print("{s} {s}", .{ f.label, f.path });
                const sc = scoreText(hay, trimmed);
                if (sc < 0) continue;
                break :blk sc + 160;
            };
            try items.append(a, .{ .kind = .favorite, .title = try a.dupe(u8, f.label), .subtitle = try a.dupe(u8, f.path), .path = try a.dupe(u8, f.path), .score = score });
        }
    }
    return finish(arena, &items);
}

fn finish(arena: std.heap.ArenaAllocator, items: *std.ArrayList(Item)) Results {
    std.sort.insertion(Item, items.items, {}, lessByScore);
    const n = @min(items.items.len, max_results);
    return .{ .arena = arena, .items = items.items[0..n] };
}

fn fromHit(a: Allocator, h: Hit) !Item {
    return .{
        .kind = switch (h.kind) {
            .app => .app,
            .folder => .folder,
            .file => .file,
        },
        .title = try a.dupe(u8, h.name),
        .subtitle = try a.dupe(u8, h.parent_dir),
        .path = try a.dupe(u8, h.path),
        .parent_dir = try a.dupe(u8, h.parent_dir),
        .extension = try a.dupe(u8, h.extension),
        .score = h.score,
    };
}

/// What Enter (or Shift+Enter = `reveal`) does with `item`.
pub fn action(item: Item, reveal: bool) Action {
    return switch (item.kind) {
        .calc => .{ .copy_text = item.path },
        .tag_view => .{ .open_tag_view = item.tags[0] },
        .favorite => .{ .navigate = item.path },
        .folder => if (item.tags.len == 0)
            .{ .navigate = item.path }
        else if (reveal)
            .{ .reveal = .{ .parent = item.parent_dir, .path = item.path } }
        else
            .{ .open_tagged = .{ .parent = item.parent_dir, .path = item.path } },
        .app => blk: {
            if (reveal) if (std.mem.findLastAny(u8, item.path, "\\/")) |i| if (i > 0) break :blk .{ .reveal = .{ .parent = item.path[0..i], .path = item.path } };
            break :blk .{ .launch_app = item.path };
        },
        .file => if (reveal) .{ .reveal = .{ .parent = item.parent_dir, .path = item.path } } else if (item.tags.len > 0) .{ .open_tagged = .{ .parent = item.parent_dir, .path = item.path } } else .{ .open_external = item.path },
    };
}

/// Whether activating `item` records MRU usage (calc and tag views do not).
pub fn tracksUsage(item: Item) bool {
    return item.kind != .calc and item.kind != .tag_view;
}

pub const Launcher = struct {
    open: bool = false,
    query: std.ArrayList(u8) = .empty,
    scope: Scope = .all,
    selected: usize = 0,
    focus_seq: u32 = 0,
    notice: ?[]const u8 = null,
    notice_until_ms: i64 = 0,
    version: u32 = 0,

    pub fn deinit(l: *Launcher, gpa: Allocator) void {
        l.query.deinit(gpa);
        if (l.notice) |n| gpa.free(n);
    }

    pub fn openWith(l: *Launcher, scope: ?Scope) void {
        if (scope) |s| l.scope = s;
        if (!l.open) {
            l.query.clearRetainingCapacity();
            l.selected = 0;
        }
        l.open = true;
        l.focus_seq +%= 1;
        l.version +%= 1;
    }

    pub fn close(l: *Launcher) void {
        l.open = false;
        l.version +%= 1;
    }

    pub fn toggle(l: *Launcher) void {
        if (l.open) l.close() else l.openWith(null);
    }

    pub fn setQuery(l: *Launcher, gpa: Allocator, q: []const u8) !void {
        l.query.clearRetainingCapacity();
        try l.query.appendSlice(gpa, q);
        l.selected = 0;
        l.version +%= 1;
    }

    pub fn setScope(l: *Launcher, s: Scope) void {
        l.scope = s;
        l.selected = 0;
        l.version +%= 1;
    }

    pub fn cycleScope(l: *Launcher) void {
        l.setScope(l.scope.next());
    }

    /// Wraps around `count` results.
    pub fn select(l: *Launcher, index: i64, count: usize) void {
        l.selected = if (count == 0) 0 else @intCast(@mod(index, @as(i64, @intCast(count))));
        l.version +%= 1;
    }

    pub fn moveSelection(l: *Launcher, delta: i64, count: usize) void {
        l.select(@as(i64, @intCast(l.selected)) + delta, count);
    }

    /// The selected item clamped into range.
    pub fn current(l: *const Launcher, items: []const Item) ?Item {
        if (items.len == 0) return null;
        return items[@min(l.selected, items.len - 1)];
    }

    pub fn showNotice(l: *Launcher, gpa: Allocator, msg: []const u8, now_ms: i64) !void {
        const copy = try gpa.dupe(u8, msg);
        if (l.notice) |n| gpa.free(n);
        l.notice = copy;
        l.notice_until_ms = now_ms + notice_ms;
        l.version +%= 1;
    }

    pub fn tick(l: *Launcher, gpa: Allocator, now_ms: i64) void {
        if (l.notice) |n| if (now_ms >= l.notice_until_ms) {
            gpa.free(n);
            l.notice = null;
            l.version +%= 1;
        };
    }
};

/// Usage counts by lowercase path.
pub const Mru = struct {
    gpa: Allocator,
    counts: std.StringArrayHashMapUnmanaged(u32) = .empty,
    dirty: bool = false,

    pub fn init(gpa: Allocator) Mru {
        return .{ .gpa = gpa };
    }

    pub fn deinit(m: *Mru) void {
        for (m.counts.keys()) |k| m.gpa.free(k);
        m.counts.deinit(m.gpa);
    }

    pub fn count(m: *const Mru, path: []const u8) u32 {
        var buf: [1024]u8 = undefined;
        if (path.len > buf.len) return 0;
        return m.counts.get(std.ascii.lowerString(&buf, path)) orelse 0;
    }

    pub fn track(m: *Mru, path: []const u8) !void {
        const t = std.mem.trim(u8, path, " \t\r\n");
        if (t.len == 0) return;
        const key = try std.ascii.allocLowerString(m.gpa, t);
        const gop = m.counts.getOrPut(m.gpa, key) catch |e| {
            m.gpa.free(key);
            return e;
        };
        if (gop.found_existing) {
            m.gpa.free(key);
            gop.value_ptr.* += 1;
        } else gop.value_ptr.* = 1;
        m.dirty = true;
    }

    fn moreUsed(ctx: *const Mru, a: usize, b: usize) bool {
        return ctx.counts.values()[a] > ctx.counts.values()[b];
    }

    /// The top 120 as JSON.
    pub fn save(m: *const Mru, gpa: Allocator) ![]u8 {
        const order = try gpa.alloc(usize, m.counts.count());
        defer gpa.free(order);
        for (order, 0..) |*o, i| o.* = i;
        std.sort.insertion(usize, order, m, moreUsed);
        var o: persist.Out = undefined;
        o.init(gpa);
        defer o.deinit();
        try o.w.beginArray();
        for (order[0..@min(order.len, max_mru)]) |i| {
            try o.w.beginObject();
            try o.kv("path", m.counts.keys()[i]);
            try o.kv("count", m.counts.values()[i]);
            try o.w.endObject();
        }
        try o.w.endArray();
        return o.finish();
    }

    pub fn load(m: *Mru, text: []const u8) !void {
        var arena: std.heap.ArenaAllocator = .init(m.gpa);
        defer arena.deinit();
        const root = persist.parse(arena.allocator(), text) orelse return;
        const list = persist.asArray(root) orelse return;
        for (list) |e| {
            const p = persist.asStr(persist.field(e, "path")) orelse continue;
            const n = persist.asNum(persist.field(e, "count")) orelse continue;
            if (p.len == 0 or n <= 0) continue;
            const key = try std.ascii.allocLowerString(m.gpa, p);
            const gop = m.counts.getOrPut(m.gpa, key) catch |err| {
                m.gpa.free(key);
                return err;
            };
            if (gop.found_existing) m.gpa.free(key);
            gop.value_ptr.* = @intFromFloat(@min(@floor(n), 1e9));
        }
        m.dirty = false;
    }
};

test {
    _ = @import("launcher_test.zig");
}
