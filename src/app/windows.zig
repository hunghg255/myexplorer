//! Explorer window registry (VeloFiles `windows.ts`): ids "main", "win-N",
//! focus, cascade placement, moving tabs between windows, command-line
//! launch targets and the tray relaunch coordinator. Native windows are
//! created by the UI from `specs`.
const std = @import("std");
const paths = @import("paths.zig");
const tabs_mod = @import("tabs.zig");
const Allocator = std.mem.Allocator;

pub const cascade_offset = 28;

pub const Position = union(enum) { center, at: struct { x: i32, y: i32 } };

pub const Spec = struct {
    id: []const u8,
    initial_path: ?[]const u8 = null,
    select_path: ?[]const u8 = null,
    /// A tab moved here from another window (taken by `takeInitialTab`).
    initial_tab: ?tabs_mod.Tab = null,
    is_primary: bool = false,
    skip_session_restore: bool = false,
    position: Position = .center,
};

pub const OpenOptions = struct {
    initial_path: ?[]const u8 = null,
    select_path: ?[]const u8 = null,
    initial_tab: ?tabs_mod.Tab = null,
    position: ?Position = null,
    /// Bounds origin of the focused window, for cascading.
    focused_origin: ?struct { x: i32, y: i32 } = null,
};

pub const Registry = struct {
    gpa: Allocator,
    specs: std.ArrayList(Spec) = .empty,
    focused: []const u8 = "main",
    next_seq: u32 = 2,
    version: u32 = 0,

    pub fn init(gpa: Allocator) !Registry {
        var r: Registry = .{ .gpa = gpa };
        try r.specs.append(gpa, .{ .id = try gpa.dupe(u8, "main"), .is_primary = true });
        r.focused = r.specs.items[0].id;
        return r;
    }

    pub fn deinit(r: *Registry) void {
        for (r.specs.items) |*s| freeSpec(r.gpa, s);
        r.specs.deinit(r.gpa);
    }

    fn freeSpec(gpa: Allocator, s: *Spec) void {
        gpa.free(s.id);
        if (s.initial_path) |p| gpa.free(p);
        if (s.select_path) |p| gpa.free(p);
        if (s.initial_tab) |*t| t.deinit(gpa);
    }

    pub fn count(r: *const Registry) usize {
        return r.specs.items.len;
    }

    pub fn find(r: *const Registry, id: []const u8) ?*Spec {
        for (r.specs.items) |*s| if (std.mem.eql(u8, s.id, id)) return s;
        return null;
    }

    /// The focused window, else the first, else "main".
    pub fn currentId(r: *const Registry) []const u8 {
        if (r.find(r.focused) != null) return r.focused;
        return if (r.specs.items.len > 0) r.specs.items[0].id else "main";
    }

    pub fn setFocused(r: *Registry, id: []const u8) void {
        const s = r.find(id) orelse return;
        r.focused = s.id;
        r.version +%= 1;
    }

    /// Opens a window; the first one again is "main" (primary). Takes
    /// ownership of `initial_tab`. Returns the id (owned by the registry).
    pub fn open(r: *Registry, o: OpenOptions) ![]const u8 {
        const gpa = r.gpa;
        const reuse_main = r.specs.items.len == 0;
        const id = if (reuse_main) try gpa.dupe(u8, "main") else try gpa.print("win-{d}", .{r.next_seq});
        if (!reuse_main) r.next_seq += 1;
        var spec: Spec = .{ .id = id, .is_primary = reuse_main, .initial_tab = o.initial_tab };
        errdefer freeSpec(gpa, &spec);
        if (o.initial_path) |p| spec.initial_path = try gpa.dupe(u8, p);
        if (o.select_path) |p| spec.select_path = try gpa.dupe(u8, p);
        spec.position = o.position orelse if (!reuse_main and o.focused_origin != null)
            .{ .at = .{ .x = o.focused_origin.?.x + cascade_offset, .y = o.focused_origin.?.y + cascade_offset } }
        else
            .center;
        try r.specs.append(gpa, spec);
        r.focused = id;
        r.version +%= 1;
        return id;
    }

    /// Focuses `id`, or opens a new window when it is gone. Returns the focused id.
    pub fn focus(r: *Registry, id: ?[]const u8) ![]const u8 {
        const target = id orelse r.currentId();
        if (r.find(target)) |s| {
            r.focused = s.id;
            return s.id;
        }
        return r.open(.{});
    }

    pub fn remove(r: *Registry, id: []const u8) void {
        for (r.specs.items, 0..) |*s, i| if (std.mem.eql(u8, s.id, id)) {
            const was_focused = std.mem.eql(u8, r.focused, id);
            var gone = r.specs.orderedRemove(i);
            if (was_focused) r.focused = if (r.specs.items.len > 0) r.specs.items[r.specs.items.len - 1].id else "main";
            freeSpec(r.gpa, &gone);
            r.version +%= 1;
            return;
        };
    }

    /// A cold-start command-line target wins over the saved session.
    pub fn markPrimarySkipSessionRestore(r: *Registry) void {
        for (r.specs.items) |*s| if (s.is_primary) {
            s.skip_session_restore = true;
        };
    }

    /// The moved-in tab for a new window's tabs store (caller owns it).
    pub fn takeInitialTab(r: *Registry, id: []const u8) ?tabs_mod.Tab {
        const s = r.find(id) orelse return null;
        defer s.initial_tab = null;
        return s.initial_tab;
    }

    /// Ids of all windows (borrowed). Caller frees the slice.
    pub fn ids(r: *const Registry, gpa: Allocator) ![][]const u8 {
        const out = try gpa.alloc([]const u8, r.specs.items.len);
        for (r.specs.items, out) |s, *o| o.* = s.id;
        return out;
    }
};

/// Moves tab `id` between two windows' stores; closes the source window when
/// it was its only tab, then focuses the target.
pub fn moveTabToWindow(r: *Registry, src: *tabs_mod.TabsStore, src_id: []const u8, dst: *tabs_mod.TabsStore, dst_id: []const u8, id: u32, index: ?usize) !bool {
    if (src_id.len == 0 or dst_id.len == 0 or std.mem.eql(u8, src_id, dst_id)) return false;
    const sole = src.tabs.items.len <= 1;
    var tab = (try src.detachTab(id, .{ .allow_last = sole, .preserve_pinned = true })) orelse return false;
    _ = dst.adoptTab(tab, index) catch |e| {
        tab.deinit(src.env.gpa);
        return e;
    };
    const target = try r.gpa.dupe(u8, dst_id);
    defer r.gpa.free(target);
    if (sole) r.remove(src_id);
    _ = try r.focus(target);
    return true;
}

/// Detaches tab `id` into a new window at `position`. Returns the new window id.
pub fn moveTabToNewWindow(r: *Registry, src: *tabs_mod.TabsStore, id: u32, position: ?Position) !?[]const u8 {
    const tab = (try src.detachTab(id, .{})) orelse return null;
    return try r.open(.{ .initial_tab = tab, .position = position });
}

pub const LaunchTarget = struct {
    /// Owned by the caller.
    path: []u8,
    /// `/select`: select the item inside its parent even when it is a folder.
    select: bool,
};

fn resolveLaunchPath(gpa: Allocator, raw: []const u8, cwd: []const u8) !?[]u8 {
    var t = std.mem.trim(u8, raw, " \t\r\n");
    if (t.len >= 2 and t[0] == '"' and t[t.len - 1] == '"') t = std.mem.trim(u8, t[1 .. t.len - 1], " \t\r\n");
    if (t.len == 0) return null;
    var owned: ?[]u8 = null;
    defer if (owned) |o| gpa.free(o);
    if (std.ascii.startsWithIgnoreCase(t, "file://")) {
        const rest = std.mem.trimStart(u8, t[5..], "/");
        const decoded = try paths.percentDecode(gpa, rest);
        defer gpa.free(decoded);
        const drive = decoded.len >= 2 and std.ascii.isAlphabetic(decoded[0]) and decoded[1] == ':';
        const p = if (drive) try gpa.dupe(u8, decoded) else try gpa.print("\\\\{s}", .{decoded});
        std.mem.replaceScalar(u8, p, '/', '\\');
        owned = p;
        t = p;
    }
    const absolute = (t.len >= 3 and std.ascii.isAlphabetic(t[0]) and t[1] == ':' and (t[2] == '\\' or t[2] == '/')) or
        std.mem.startsWith(u8, t, "\\\\") or t[0] == '/';
    if (absolute or cwd.len == 0) return try gpa.dupe(u8, t);
    return try gpa.print("{s}\\{s}", .{ std.mem.trimEnd(u8, cwd, "\\/"), t });
}

/// Explorer-style arguments: `/select,"p"`, `/select=p`, `/select:p`,
/// `--select=p`, `-select,p`, `/select p`, `--select p`, a bare path (quoted,
/// relative to `cwd`, or a `file://` URL). Other switches are ignored.
pub fn parseLaunchTarget(gpa: Allocator, args: []const []const u8, cwd: []const u8) !?LaunchTarget {
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = std.mem.trim(u8, args[i], " \t\r\n");
        if (arg.len == 0) continue;
        const prefixed = for ([_][]const u8{ "/select,", "/select=", "/select:", "--select=", "-select," }) |pre| {
            if (std.ascii.startsWithIgnoreCase(arg, pre)) break pre.len;
        } else null;
        if (prefixed) |n| {
            if (try resolveLaunchPath(gpa, arg[n..], cwd)) |p| return .{ .path = p, .select = true };
            continue;
        }
        if (std.ascii.eqlIgnoreCase(arg, "/select") or std.ascii.eqlIgnoreCase(arg, "--select") or std.ascii.eqlIgnoreCase(arg, "-select")) {
            if (i + 1 < args.len) if (try resolveLaunchPath(gpa, args[i + 1], cwd)) |p| return .{ .path = p, .select = true };
            continue;
        }
        if (arg[0] == '-' or arg[0] == '/') continue;
        if (try resolveLaunchPath(gpa, arg, cwd)) |p| return .{ .path = p, .select = false };
    }
    return null;
}

/// What to do for a relaunch (up to two steps, in order).
pub const Relaunch = enum { show, new_tab, new_window, target_in_active, target_in_new_window };

pub const Steps = struct {
    buf: [2]Relaunch = undefined,
    len: u8 = 0,

    fn add(s: *Steps, r: Relaunch) void {
        s.buf[s.len] = r;
        s.len += 1;
    }

    pub fn slice(s: *const Steps) []const Relaunch {
        return s.buf[0..s.len];
    }
};

/// Merges the OS `reopen` and `second instance` events of one relaunch, so a
/// window hidden in the tray comes back once instead of also opening another.
pub const RelaunchCoordinator = struct {
    defer_ms: i64 = 50,
    pending_since: ?i64 = null,
    pending_due: i64 = 0,
    snapshot_visible: bool = false,
    snapshot_at: i64 = std.math.minInt(i64) / 2,
    last_second_instance: i64 = std.math.minInt(i64) / 2,

    pub fn handleReopen(c: *RelaunchCoordinator, now: i64, has_visible: bool) void {
        if (now - c.last_second_instance < 250) return;
        if (c.pending_since == null) {
            c.snapshot_visible = has_visible;
            c.snapshot_at = now;
        }
        c.pending_since = now;
        c.pending_due = now + c.defer_ms;
    }

    /// Call each frame: true when the deferred reopen fires (show the window).
    pub fn tick(c: *RelaunchCoordinator, now: i64) bool {
        if (c.pending_since == null or now < c.pending_due) return false;
        c.pending_since = null;
        return true;
    }

    pub fn handleSecondInstance(c: *RelaunchCoordinator, now: i64, has_visible: bool, single_window: bool, has_target: bool) Steps {
        c.last_second_instance = now;
        const had_pending = c.pending_since != null;
        c.pending_since = null;
        const visible = if (had_pending) c.snapshot_visible else if (now - c.snapshot_at < 500) c.snapshot_visible else has_visible;
        var out: Steps = .{};
        if (!has_target) {
            if (!visible) {
                out.add(.show);
            } else if (single_window) {
                out.add(.show);
                out.add(.new_tab);
            } else out.add(.new_window);
            return out;
        }
        out.add(if (single_window or !visible) .target_in_active else .target_in_new_window);
        return out;
    }
};

test {
    _ = @import("windows_test.zig");
}
