//! File drag and drop decisions (VeloFiles `dragDrop.ts`): which drop
//! targets accept a drag, what a drop does, when to hand the drag to the OS
//! (pointer left the window) and the self-drop guard after that. The UI
//! measures target rectangles and calls these with plain values.
const std = @import("std");
const types = @import("../core/fs/types.zig");
const paths = @import("paths.zig");
const tags_mod = @import("tags.zig");
const Allocator = std.mem.Allocator;

pub const shelf_sentinel = "__shelf__";
pub const favorites_sentinel = "__favorites__";
pub const tab_bar_sentinel = "__tabbar__";
pub const tags_tab_sentinel = "__tags_tab__";

/// Pointer this far outside the window starts an OS drag.
pub const handoff_margin = 4;
/// A dropped path equal to a just-dragged-out one is ignored this long after.
pub const self_drop_window_ms = 500;
pub const tab_split_dwell_ms = 400;
pub const tab_split_dwell_tolerance = 8;

pub const TargetKind = enum { folder, tab, sidebar, pane, shelf, favorites, tab_bar, tag, tags_tab };

pub const Rect = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,

    pub fn contains(r: Rect, x: f32, y: f32) bool {
        return x >= r.x and x <= r.x + r.w and y >= r.y and y <= r.y + r.h;
    }
};

pub const Target = struct {
    id: []const u8,
    kind: TargetKind,
    /// A folder, a sentinel, or a tag color name for `.tag`.
    dest_path: []const u8,
    label: []const u8 = "",
    /// Higher wins when targets overlap.
    priority: i32 = 0,
    rect: Rect,
};

pub const FileDrag = struct {
    paths: []const []const u8,
    /// Real folders among `paths` (pinnable, openable in tabs).
    dir_paths: []const []const u8,
    mode: types.TransferKind = .move,
    from_sidebar_shortcut: bool = false,
    from_shelf: bool = false,
};

/// Folders of `dirs` that can be pinned or opened (no archive or virtual paths). Caller frees.
pub fn cleanDirPaths(gpa: Allocator, dirs: []const []const u8) ![][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(gpa);
    for (dirs) |d| if (!paths.isArchiveView(d) and !paths.isVirtualView(d)) try out.append(gpa, d);
    return out.toOwnedSlice(gpa);
}

fn anyLocal(list: []const []const u8) bool {
    for (list) |p| if (!paths.isArchiveView(p) and !paths.isVirtualView(p)) return true;
    return false;
}

/// Lowercase without trailing separators; a bare drive keeps its `\`.
fn keyOf(buf: []u8, p: []const u8) ?[]const u8 {
    const clean = std.mem.trimEnd(u8, p, "\\/");
    if (clean.len + 1 > buf.len) return null;
    const low = std.ascii.lowerString(buf, clean);
    if (low.len == 2 and std.ascii.isAlphabetic(low[0]) and low[1] == ':') {
        buf[2] = '\\';
        return buf[0..3];
    }
    return low;
}

/// Whether `drag` may drop on `target` (VeloFiles `canDropOnTarget`).
pub fn canDrop(drag: FileDrag, target: Target) bool {
    const k = target.kind;
    const dest = target.dest_path;
    if (drag.from_sidebar_shortcut and (k == .favorites or k == .sidebar)) return false;
    if (k == .shelf or std.mem.eql(u8, dest, shelf_sentinel)) return !drag.from_shelf and anyLocal(drag.paths);
    if (k == .tag or k == .tags_tab or std.mem.eql(u8, dest, tags_tab_sentinel)) return anyLocal(drag.paths);
    if (k == .favorites or k == .tab_bar or std.mem.eql(u8, dest, favorites_sentinel) or std.mem.eql(u8, dest, tab_bar_sentinel))
        return drag.dir_paths.len > 0;
    if (dest.len == 0 or paths.isNonDirectoryPath(dest)) return false;
    const all_archive = for (drag.paths) |p| {
        if (!paths.isArchiveView(p)) break false;
    } else true;
    if (all_archive) return drag.paths.len > 0;
    var dbuf: [1024]u8 = undefined;
    const dst = keyOf(&dbuf, dest) orelse return false;
    if (dst.len == 0) return false;
    var all_in_dest = true;
    for (drag.paths) |src| {
        if (paths.isArchiveView(src)) return false;
        var sbuf: [1024]u8 = undefined;
        const s = keyOf(&sbuf, src) orelse return false;
        if (s.len == 0 or std.mem.eql(u8, s, dst)) return false;
        const below = dst.len > s.len and std.mem.startsWith(u8, dst, s) and (s[s.len - 1] == '\\' or dst[s.len] == '\\' or dst[s.len] == '/');
        if (below) return false;
        var pbuf: [1024]u8 = undefined;
        const parent = paths.parentDir(src) orelse {
            all_in_dest = false;
            continue;
        };
        const pk = keyOf(&pbuf, parent) orelse "";
        if (!std.mem.eql(u8, pk, dst)) all_in_dest = false;
    }
    return !all_in_dest;
}

/// The accepting target under the pointer (highest priority first).
pub fn hitTest(x: f32, y: f32, drag: FileDrag, targets: []const Target) ?usize {
    var best: ?usize = null;
    for (targets, 0..) |t, i| {
        if (!t.rect.contains(x, y) or !canDrop(drag, t)) continue;
        if (best == null or t.priority > targets[best.?].priority) best = i;
    }
    return best;
}

/// Whether the pointer left the window far enough to hand the drag to the OS.
pub fn leftWindow(x: f32, y: f32, width: f32, height: f32) bool {
    if (width <= 0 or height <= 0) return false;
    const m: f32 = handoff_margin;
    return x < -m or y < -m or x > width + m or y > height + m;
}

/// The local paths an OS drag would carry (sidebar shortcuts never hand off). Caller frees.
pub fn handoffPaths(gpa: Allocator, drag: FileDrag) ![][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(gpa);
    if (drag.from_sidebar_shortcut) return out.toOwnedSlice(gpa);
    for (drag.paths) |p| if (p.len > 0 and !paths.isArchiveView(p) and !paths.isNonDirectoryPath(p)) try out.append(gpa, p);
    return out.toOwnedSlice(gpa);
}

pub const DropAction = union(enum) {
    none,
    add_to_shelf,
    pin_folders,
    open_folders_in_tabs,
    tag: tags_mod.Color,
    /// `transfer_flow.planDrop` (extract when all are archive items).
    transfer: struct { mode: types.TransferKind, dest: []const u8 },
};

/// What dropping `drag` on `target` does.
pub fn dropAction(drag: FileDrag, target: Target) DropAction {
    return switch (target.kind) {
        .shelf => .add_to_shelf,
        .favorites => .pin_folders,
        .tab_bar => .open_folders_in_tabs,
        .tag => if (std.meta.stringToEnum(tags_mod.Color, target.dest_path)) |c| .{ .tag = c } else .none,
        // Hovering the Tags tab only reveals the color rows.
        .tags_tab => .none,
        else => .{ .transfer = .{ .mode = drag.mode, .dest = target.dest_path } },
    };
}

/// Ctrl held while dragging copies; otherwise moves.
pub fn modeFor(copy_key: bool) types.TransferKind {
    return if (copy_key) .copy else .move;
}

/// Paths just handed to an outbound OS drag, to ignore them if they are
/// dropped straight back onto their own folder.
pub const RecentExternal = struct {
    gpa: Allocator,
    keys: std.ArrayList([]const u8) = .empty,
    in_flight: bool = false,
    finished_at: ?i64 = null,

    pub fn init(gpa: Allocator) RecentExternal {
        return .{ .gpa = gpa };
    }

    pub fn deinit(r: *RecentExternal) void {
        r.clear();
        r.keys.deinit(r.gpa);
    }

    fn clear(r: *RecentExternal) void {
        for (r.keys.items) |k| r.gpa.free(k);
        r.keys.clearRetainingCapacity();
        r.finished_at = null;
    }

    pub fn begin(r: *RecentExternal, list: []const []const u8) !void {
        r.clear();
        for (list) |p| {
            var buf: [1024]u8 = undefined;
            const k = keyOf(&buf, p) orelse continue;
            const owned = try r.gpa.dupe(u8, k);
            r.keys.append(r.gpa, owned) catch |e| {
                r.gpa.free(owned);
                return e;
            };
        }
        r.in_flight = true;
    }

    pub fn finish(r: *RecentExternal, now_ms: i64) void {
        r.in_flight = false;
        r.finished_at = now_ms;
    }

    pub fn isRecent(r: *RecentExternal, path: []const u8, now_ms: i64) bool {
        if (r.keys.items.len == 0) return false;
        if (r.finished_at) |at| if (now_ms - at > self_drop_window_ms) {
            r.clear();
            return false;
        };
        var buf: [1024]u8 = undefined;
        const k = keyOf(&buf, path) orelse return false;
        for (r.keys.items) |x| if (std.mem.eql(u8, x, k)) return true;
        return false;
    }
};

/// External OS drop onto `dest`: the paths to copy (drops into themselves and
/// an outbound drag landing back in its own folder are ignored). Caller frees.
pub fn importPaths(gpa: Allocator, dropped: []const []const u8, dest: []const u8, recent: *RecentExternal, now_ms: i64) ![][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(gpa);
    if (dest.len == 0 or paths.isNonDirectoryPath(dest)) return out.toOwnedSlice(gpa);
    for (dropped) |p| {
        if (@import("transfer_flow.zig").isSameOrAncestor(p, dest)) continue;
        if (recent.isRecent(p, now_ms)) {
            const parent = paths.parentDir(p) orelse "";
            if (std.ascii.eqlIgnoreCase(std.mem.trimEnd(u8, parent, "\\/"), std.mem.trimEnd(u8, dest, "\\/"))) continue;
        }
        try out.append(gpa, p);
    }
    return out.toOwnedSlice(gpa);
}

test {
    _ = @import("drag_drop_test.zig");
}
