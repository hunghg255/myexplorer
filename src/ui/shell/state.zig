//! What a window's views keep between frames: widget states (tab strip,
//! breadcrumb, lists, marquees, menus, text buffers) and the file drag in
//! progress. App state stays in app/ (the tabs store, `WindowUi`); this is
//! only the views' own memory, owned by the window model (glue `Win`).
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const fs = @import("../../core/fs/fs.zig");
const app = @import("../../app/app.zig");
const tab_strip = @import("../widgets/tab_strip.zig");
const breadcrumb = @import("../widgets/breadcrumb.zig");
const columns_header = @import("../widgets/columns_header.zig");
const vlist = @import("../widgets/virtual_list.zig");
const marquee = @import("../widgets/marquee.zig");
const miller = @import("../widgets/miller.zig");
const Allocator = std.mem.Allocator;

/// One file pane's widgets.
pub const PaneUi = struct {
    gpa: Allocator,
    list: vlist.State = .{},
    sel: vlist.Selection = .{},
    /// What `sel` was built from (tabs store version, listing).
    sel_sig: u64 = 0,
    marquee: marquee.State = .{},
    miller: miller.State = .{},
    columns: [4]columns_header.Column = undefined,
    groups: std.ArrayList(vlist.Group) = .empty,
    /// Collapsed group labels (by label hash) for this listing.
    collapsed: std.AutoHashMapUnmanaged(u64, void) = .empty,
    entry_menu: ui.Menu = .{},
    blank_menu: ui.Menu = .{},
    group_menu: ui.Menu = .{},
    rename: ui.TextBuffer = .{},
    rename_focus: bool = false,
    rename_frames: u32 = 0,
    /// The last selection scroll / focus requests handled.
    scroll_seq: u32 = 0,
    focus_seq: u32 = 0,
    /// Miller columns: listings of the ancestors (by path), loaded by jobs.
    miller_cache: std.StringArrayHashMapUnmanaged(fs.Listing) = .empty,
    miller_pending: std.StringHashMapUnmanaged(void) = .empty,
    /// What the cached listings were loaded under (refresh tick, hidden items).
    miller_sig: u64 = 0,

    pub fn init(gpa: Allocator) PaneUi {
        return .{ .gpa = gpa };
    }

    pub fn deinit(p: *PaneUi) void {
        p.sel.deinit(p.gpa);
        p.marquee.deinit();
        p.groups.deinit(p.gpa);
        p.collapsed.deinit(p.gpa);
        p.clearMiller();
        p.miller_cache.deinit(p.gpa);
        p.miller_pending.deinit(p.gpa);
    }

    pub fn clearMiller(p: *PaneUi) void {
        for (p.miller_cache.keys(), p.miller_cache.values()) |k, *l| {
            p.gpa.free(k);
            l.deinit();
        }
        p.miller_cache.clearRetainingCapacity();
        var it = p.miller_pending.keyIterator();
        while (it.next()) |k| p.gpa.free(k.*);
        p.miller_pending.clearRetainingCapacity();
    }

    /// The visible entries changed: the selection bitset is rebuilt.
    pub fn listingChanged(p: *PaneUi) void {
        p.sel_sig = 0;
    }

    /// Fills the rename field with `e`'s name, its stem selected.
    pub fn beginRename(p: *PaneUi, e: fs.FileEntry) void {
        p.rename.set(e.name);
        const dot = if (e.is_dir) null else std.mem.findScalarLast(u8, e.name, '.');
        const stem = if (dot) |d| (if (d == 0) e.name.len else d) else e.name.len;
        p.rename.select(0, stem);
        p.rename_focus = true;
        p.rename_frames = 0;
    }
};

pub const Drag = struct {
    /// Pressed on an entry; not past the threshold yet.
    pending: bool = false,
    active: bool = false,
    start: ui.Point = .{},
    from_pane: u1 = 0,
    /// From a sidebar shortcut (reorder / unpin, never transferred).
    from_sidebar: bool = false,
    from_zone: app.prefs.ShortcutZone = .favorites,
    /// Ctrl held: copy rather than move.
    copy: bool = false,
    paths: std.ArrayList([]const u8) = .empty,
    label: []const u8 = "",
    icon: []const u8 = "file",
};

/// The Recycle Bin view's widgets (the model is `Win.trash`).
pub const TrashUi = struct {
    filter: ui.TextBuffer = .{},
    sort_select: ui.SelectState = .{},
    menu: ui.Menu = .{},
    /// The item the menu is for (its id), in the menu's frame.
    menu_id: [1024]u8 = undefined,
    menu_id_len: usize = 0,
    confirm_dlg: ui.OverlayState = .{},
    /// "Move to Recycle Bin" was refused: delete permanently instead?
    fallback_dlg: ui.OverlayState = .{},

    pub fn menuId(t: *const TrashUi) []const u8 {
        return t.menu_id[0..t.menu_id_len];
    }

    pub fn setMenuId(t: *TrashUi, id: []const u8) void {
        const n = @min(id.len, t.menu_id.len);
        @memcpy(t.menu_id[0..n], id[0..n]);
        t.menu_id_len = n;
    }
};

/// The disk tree view's widgets.
pub const DiskTreeUi = struct {
    filter: ui.TextBuffer = .{},
    filter_focus: bool = false,
    menu: ui.Menu = .{},
    /// The path the context menu is for.
    menu_path: [1024]u8 = undefined,
    menu_path_len: usize = 0,
    menu_is_dir: bool = false,
    metric_select: ui.SelectState = .{},
    sort_select: ui.SelectState = .{},
    depth_select: ui.SelectState = .{},
    /// The scan workers preset menu in the toolbar.
    worker_menu: ui.Menu = .{},
    list: vlist.State = .{},

    pub fn menuPath(d: *const DiskTreeUi) []const u8 {
        return d.menu_path[0..d.menu_path_len];
    }

    pub fn setMenuPath(d: *DiskTreeUi, path: []const u8, is_dir: bool) void {
        const n = @min(path.len, d.menu_path.len);
        @memcpy(d.menu_path[0..n], path[0..n]);
        d.menu_path_len = n;
        d.menu_is_dir = is_dir;
    }
};

pub const ViewState = struct {
    gpa: Allocator,
    strip: tab_strip.State = .{},
    tab_menu: ui.Menu = .{},
    tab_menu_for: ?u32 = null,
    /// Tab drags onto tabs and the workspace, pane-header drags.
    tab_drag: @import("tab_drag.zig").State = .{},
    crumbs: breadcrumb.State = .{},
    crumb_items: std.ArrayList(breadcrumb.MenuItem) = .empty,
    crumb_arena: std.heap.ArenaAllocator,
    /// Autocomplete: the folder listed for suggestions, and its listing.
    suggest_dir: []u8 = &.{},
    suggest_listing: ?fs.Listing = null,
    suggest_loading: bool = false,
    search: ui.TextBuffer = .{},
    search_focus: bool = false,
    search_for: u64 = 0,
    new_menu: ui.Menu = .{},
    sort_menu: ui.Menu = .{},
    view_menu: ui.Menu = .{},
    tag_menu: ui.Menu = .{},
    sidebar_menu: ui.Menu = .{},
    sidebar_menu_path: std.ArrayList(u8) = .empty,
    /// The sidebar's Favorites (0) or Tags (1) tab.
    sidebar_tab: usize = 0,
    dialog_name: ui.TextBuffer = .{},
    dialog_focus: bool = false,
    conflict_all: bool = false,
    /// Height of the shelf, banners and status bar under the files (last
    /// frame), so toasts stack above them.
    dock_height: f32 = 0,
    confirm_dlg: ui.OverlayState = .{},
    entry_dlg: ui.OverlayState = .{},
    conflict_dlg: ui.OverlayState = .{},
    panes: [2]PaneUi,
    drag: Drag = .{},
    /// Drop targets measured this frame (the drag's hit test).
    targets: std.ArrayList(Target) = .empty,
    target_arena: std.heap.ArenaAllocator,
    hover_target: ?usize = null,
    /// Archive, batch rename and properties dialogs.
    dlg: @import("../dialogs/state.zig").DialogState = .{},
    /// The shelf panel and the disk tree view.
    shelf_menu: ui.Menu = .{},
    disktree: DiskTreeUi = .{},
    trash: TrashUi = .{},

    pub const Target = app.drag_drop.Target;

    pub fn init(gpa: Allocator) ViewState {
        var v: ViewState = .{ .gpa = gpa, .panes = .{ .init(gpa), .init(gpa) }, .crumb_arena = .init(gpa), .target_arena = .init(gpa) };
        for (&v.panes) |*p| p.columns = defaultColumns();
        return v;
    }

    pub fn deinit(v: *ViewState) void {
        for (&v.panes) |*p| p.deinit();
        v.crumb_items.deinit(v.gpa);
        v.crumb_arena.deinit();
        v.gpa.free(v.suggest_dir);
        if (v.suggest_listing) |*l| l.deinit();
        v.sidebar_menu_path.deinit(v.gpa);
        v.clearDrag();
        v.drag.paths.deinit(v.gpa);
        v.targets.deinit(v.gpa);
        v.target_arena.deinit();
    }

    pub fn clearDrag(v: *ViewState) void {
        for (v.drag.paths.items) |p| v.gpa.free(p);
        v.drag.paths.clearRetainingCapacity();
        v.drag.pending = false;
        v.drag.active = false;
        v.hover_target = null;
    }

    pub fn beginTargets(v: *ViewState) void {
        v.targets.clearRetainingCapacity();
        _ = v.target_arena.reset(.retain_capacity);
    }

    /// Adds a drop target (its strings copied) while a drag is active.
    pub fn addTarget(v: *ViewState, t: Target) void {
        if (!v.drag.active) return;
        const a = v.target_arena.allocator();
        var x = t;
        x.id = a.dupe(u8, t.id) catch return;
        x.dest_path = a.dupe(u8, t.dest_path) catch return;
        v.targets.append(v.gpa, x) catch {};
    }

    /// The target hovered in the last frame, if it is `id`.
    pub fn hovered(v: *const ViewState, id: []const u8) bool {
        const i = v.hover_target orelse return false;
        if (!v.drag.active or i >= v.targets.items.len) return false;
        return std.mem.eql(u8, v.targets.items[i].id, id);
    }
};

pub fn defaultColumns() [4]columns_header.Column {
    return .{
        .{ .title = "", .width = 280, .default = 280, .min = 140, .max = 800 },
        .{ .title = "", .width = 150, .default = 150, .min = 88, .max = 280 },
        .{ .title = "", .width = 120, .default = 120, .min = 64, .max = 260 },
        .{ .title = "", .width = 96, .default = 96, .min = 64, .max = 220, .alignment = .end },
    };
}
