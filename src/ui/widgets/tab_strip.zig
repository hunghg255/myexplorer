//! A browser-style tab strip for a hidden title bar: tabs with an icon, a
//! title, a close or an unpin button; pinned tabs compact; reordered by
//! dragging (a 3 pt accent bar shows where it goes), and a drag that leaves
//! the strip reported so the app can detach or merge the tab. Overflow
//! scrolls sideways with chevrons, keeping the active tab in view. Empty
//! space after the "+" button is left free: the window's title bar drag
//! region (docs/windows.md "Title bars").
//!
//!     const r = tab_strip.tabStrip(c, &s.strip, tabs, s.active, .{});
//!     if (r.selected) |i| s.active = i;
//!     if (r.closed) |i| s.close(i);
//!     if (r.moved) |m| s.move(m.from, m.to);
//!     if (r.drag) |d| if (d.released and d.outside) s.detach(d.index, d.pos);
//!     if (r.new_tab) s.newTab();
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const theme = @import("../theme.zig");
const icons = @import("../icons.zig");
const common = @import("common.zig");

pub const Tab = struct {
    title: []const u8,
    icon: []const u8 = "folder",
    /// The icon's tone while the tab is active (muted otherwise).
    tone: icons.Tone = .folder,
    pinned: bool = false,
    /// Shows the close button (VeloFiles hides it on the last tab).
    closable: bool = true,
    /// Something dragged over it may drop into it.
    drop_hover: bool = false,
    /// Identifies the tab across frames as tabs move.
    key: u64,
};

pub const Options = struct {
    width: ui.Length = .fill,
    /// The strip's height (the title bar); tabs sit at its bottom.
    height: f32 = 40,
    tab_height: f32 = 32,
    min_width: f32 = 96,
    max_width: f32 = 196,
    pinned_width: f32 = 56,
    gap: f32 = 4,
    /// How far a press moves before it drags the tab.
    drag_threshold: f32 = 8,
    /// Room kept free after the "+" button for the window's drag region.
    drag_region: f32 = 36,
    new_tab_button: bool = true,
    /// Labels (from the catalog) for tooltips and assistive technology.
    new_tab_label: []const u8 = "New tab",
    new_tab_shortcut: []const u8 = "Ctrl+T",
    close_label: []const u8 = "Close tab",
    unpin_label: []const u8 = "Unpin tab",
    /// The tab a drag would split into (the app decides): it shows as a
    /// drop target, and releasing there moves nothing.
    split_target: ?usize = null,
};

/// A drag in progress, kept by the app in `State`.
pub const Drag = struct {
    index: usize,
    key: u64,
    start: ui.Point,
    /// Past the threshold: the tab follows the pointer.
    active: bool = false,
};

pub const State = struct {
    drag: ?Drag = null,
    /// The active tab and the tab count when last built: a change scrolls
    /// the active tab into view.
    last_active: usize = std.math.maxInt(usize),
    last_count: usize = 0,
    /// Where the strip is gliding to (points), if anywhere.
    scroll_target: ?f32 = null,
};

pub const DragReport = struct {
    index: usize,
    /// The pointer, in window points.
    pos: ui.Point,
    /// The pointer is off the strip (below it, above it, past its ends).
    outside: bool,
    /// The tab under the pointer, other than the dragged one.
    over: ?usize,
    /// The pointer's x inside `over`, and that tab's width (edge margins).
    over_x: f32 = 0,
    over_w: f32 = 0,
    /// The button went up in this event: the drag ends.
    released: bool,
};

pub const Result = struct {
    selected: ?usize = null,
    closed: ?usize = null,
    unpinned: ?usize = null,
    new_tab: bool = false,
    /// A drag inside the strip dropped the tab at `to` (its index once
    /// moved).
    moved: ?struct { from: usize, to: usize } = null,
    /// The tab right-clicked, and where (for a context menu).
    menu: ?usize = null,
    menu_at: ui.Point = .{},
    drag: ?DragReport = null,
};

pub const Layout = struct {
    tab_width: f32,
    content: f32,
    overflow: bool,
};

const chevrons_w: f32 = 56;
const new_tab_w: f32 = 30;

/// Tab widths for `count` tabs (`pinned` of them pinned) in `room` points.
pub fn layout(count: usize, pinned: usize, room: f32, opts: Options) Layout {
    const unpinned = count - pinned;
    const gaps = opts.gap * @as(f32, @floatFromInt(count -| 1));
    const pinned_total = opts.pinned_width * @as(f32, @floatFromInt(pinned));
    var w = opts.max_width;
    if (unpinned > 0) {
        const share = (room - gaps - pinned_total) / @as(f32, @floatFromInt(unpinned));
        w = std.math.clamp(@floor(share), opts.min_width, opts.max_width);
    }
    const content = pinned_total + w * @as(f32, @floatFromInt(unpinned)) + gaps;
    return .{ .tab_width = w, .content = content, .overflow = content > room + 0.5 };
}

fn widthOf(t: Tab, l: Layout, opts: Options) f32 {
    return if (t.pinned) opts.pinned_width else l.tab_width;
}

/// The left edge of tab `i` in the strip's content.
fn xOf(tabs: []const Tab, i: usize, l: Layout, opts: Options) f32 {
    var x: f32 = 0;
    for (tabs[0..i]) |t| x += widthOf(t, l, opts) + opts.gap;
    return x;
}

/// Where the dragged tab `from` goes for the pointer at content `px`: its
/// index among the others.
pub fn insertIndex(tabs: []const Tab, from: usize, px: f32, l: Layout, opts: Options) usize {
    var to: usize = 0;
    var x: f32 = 0;
    for (tabs, 0..) |t, i| {
        const w = widthOf(t, l, opts);
        if (i != from and x + w / 2 < px) to += 1;
        x += w + opts.gap;
    }
    return to;
}

pub fn tabStrip(c: *ui.Context, s: *State, tabs: []const Tab, active: usize, opts: Options) Result {
    const th = c.theme;
    var r: Result = .{};
    const strip = c.open(.{ .direction = .row, .width = opts.width, .height = .{ .px = opts.height }, .align_items = .end, .padding = .{ .left = 8, .right = 0 }, .gap = 6 }, "tab-strip");
    defer c.end();
    const strip_rect = c.rects.get(c.node(strip).id);
    var pinned: usize = 0;
    for (tabs) |t| pinned += @intFromBool(t.pinned);
    const total_w = if (strip_rect) |sr| sr.w else c.size.w;
    var room = total_w - 8 - (if (opts.new_tab_button) new_tab_w + 6 else 0) - opts.drag_region;
    var l = layout(tabs.len, pinned, room, opts);
    if (l.overflow) {
        room -= chevrons_w;
        l = layout(tabs.len, pinned, room, opts);
    }
    const view_w = @max(0, @min(l.content, room));
    const scroll_id = c.peekId("tab-scroll");

    if (l.overflow) chevron(c, s, scroll_id, "chevron-left", -1, view_w, l.content);
    _ = c.open(.{ .direction = .row, .width = .{ .px = view_w }, .height = .{ .px = opts.tab_height }, .scroll = true, .scrollbar = false, .gap = opts.gap }, "tab-scroll");
    const row_rect = c.rects.get(scroll_id);
    const offset = c.scroll.get(scroll_id) orelse 0;
    for (tabs, 0..) |t, i| {
        c.keyed(t.key);
        tab(c, s, &r, t, i, i == active, widthOf(t, l, opts), opts);
    }
    dragFeedback(c, s, &r, tabs, l, opts, row_rect, strip_rect, offset);
    c.end();
    if (l.overflow) chevron(c, s, scroll_id, "chevron-right", 1, view_w, l.content);

    if (opts.new_tab_button) {
        _ = c.open(.{ .padding = .{ .bottom = 4 } }, "tab-new");
        if (common.iconButton(c, "plus", .{ .size = 24, .icon_size = 14, .round = true, .outline = true, .label = opts.new_tab_label, .shortcut = opts.new_tab_shortcut }).clicked) r.new_tab = true;
        c.end();
    }
    // The rest of the strip moves the window.
    _ = c.leaf(.{ .height = .fill, .grow = 1, .min_width = opts.drag_region }, .none, "tab-grab");

    revealActive(c, s, tabs, active, l, opts, scroll_id, view_w, offset);
    glide(c, s, scroll_id, @max(0, l.content - view_w));
    c.describe(c.node(strip).id, .{ .role = .tab_list });
    _ = th;
    return r;
}

fn tab(c: *ui.Context, s: *State, r: *Result, t: Tab, i: usize, is_active: bool, w: f32, opts: Options) void {
    const th = c.theme;
    const tk = theme.tokens(c);
    const m = theme.metrics(c);
    // Taller than the row by the radius: the row clips its bottom corners,
    // so the tab's top alone is rounded and it joins the bar below.
    const box = c.open(.{
        .direction = .row,
        .width = .{ .px = w },
        .height = .{ .px = opts.tab_height + m.radius_lg },
        .padding = .{ .left = 8, .right = 6, .bottom = m.radius_lg },
        .gap = 6,
        .align_items = .center,
        .radius = m.radius_lg,
        .control = true,
    }, null);
    const it = c.interact(box, .{ .focusable = true, .keys = true });
    const dragging = if (s.drag) |d| d.active and d.key == t.key else false;
    const hover = c.animate(it.id, 0, if (it.hovered and !is_active) 1 else 0, theme.Motion.speed(theme.Motion.fast));
    const n = c.node(box);
    if (t.drop_hover) {
        n.style.background = tk.drop_fill;
        n.style.border = tk.drop_border;
    } else if (is_active) {
        n.style.background = th.surface;
        n.style.border = th.border;
        n.style.shadow = .{ .color = th.shadow.alpha(0.5), .blur = 2, .y = 0 };
    } else if (hover > 0.01) n.style.background = tk.hover.alpha(hover * tk.hover.a);
    if (it.focused and c.focus_visible) n.style.border = th.ring;
    if (dragging) {
        n.style.opacity = theme.metrics(c).faded;
        const d = s.drag.?;
        n.style.offset.x = c.input.mouse.x - d.start.x;
    }

    if (it.pressed and c.input.pressed) s.drag = .{ .index = i, .key = t.key, .start = c.input.mouse };
    // Chosen on release, not press: a dragged tab leaves the active one
    // shown, so it can drop onto the workspace beside it.
    if (it.clicked and !is_active and r.selected == null and !dragging) r.selected = i;
    if (common.middleClicked(c, it) and t.closable and !t.pinned) r.closed = i;
    if (common.rightClicked(c, it)) {
        r.menu = i;
        r.menu_at = c.input.mouse;
    }

    icons.icon(c, t.icon, .{ .size = 14, .tone = if (is_active) t.tone else .muted });
    if (!t.pinned) {
        const style: ui.TextStyle = .{ .size = theme.fontSize(c, 12), .weight = if (is_active) .medium else .regular, .color = if (is_active) th.text else th.muted };
        const text_w = w - 8 - 6 - 14 - 6 - (if (t.closable) @as(f32, 26) else 0);
        _ = c.open(.{ .grow = 1, .clip = true }, null);
        common.fitText(c, t.title, style, text_w);
        c.end();
        if (t.closable and common.iconButton(c, "x", .{ .size = 20, .icon_size = 12, .tone = .muted, .label = opts.close_label, .key = "close" }).clicked) r.closed = i;
    } else {
        if (common.iconButton(c, "pin", .{ .size = 20, .icon_size = 12, .tone = .primary, .label = opts.unpin_label, .key = "unpin" }).clicked) r.unpinned = i;
    }
    c.end();
    c.describe(it.id, .{ .role = .tab, .label = t.title, .selected = is_active, .pos_in_set = @intCast(i + 1) });
    if (t.pinned) ui.tooltip(c, it, t.title);
}

/// Follows the drag: starts it past the threshold, shows where the tab
/// goes, reports it, and ends it.
fn dragFeedback(c: *ui.Context, s: *State, r: *Result, tabs: []const Tab, l: Layout, opts: Options, row_rect: ?ui.Rect, strip_rect: ?ui.Rect, offset: f32) void {
    const d = &(s.drag orelse return);
    // The tab may have moved or gone since the press.
    const from = for (tabs, 0..) |t, i| {
        if (t.key == d.key) break i;
    } else {
        s.drag = null;
        return;
    };
    d.index = from;
    const mouse = c.input.mouse;
    if (!d.active) {
        if (!c.input.down) {
            s.drag = null;
            return;
        }
        if (@abs(mouse.x - d.start.x) < opts.drag_threshold and @abs(mouse.y - d.start.y) < opts.drag_threshold) return;
        d.active = true;
        c.changed = true;
    }
    const rr = row_rect orelse return;
    const sr = strip_rect orelse rr;
    const outside = mouse.y < sr.y - 8 or mouse.y > sr.y + sr.h + 12 or mouse.x < sr.x - 24 or mouse.x > sr.x + sr.w + 24;
    const px = mouse.x - rr.x + offset;
    const to = insertIndex(tabs, from, px, l, opts);
    var over: ?usize = null;
    var over_x: f32 = 0;
    var over_w: f32 = 0;
    for (tabs, 0..) |t, i| {
        const x = xOf(tabs, i, l, opts);
        if (i != from and px >= x and px < x + widthOf(t, l, opts)) {
            over = i;
            over_x = px - x;
            over_w = widthOf(t, l, opts);
        }
    }
    const released = !c.input.down;
    r.drag = .{ .index = from, .pos = mouse, .outside = outside, .over = over, .over_x = over_x, .over_w = over_w, .released = released };
    c.wants_moves = true;
    const splitting = opts.split_target != null and opts.split_target == over;
    if (!outside and to != from and !splitting) {
        // The bar at the edge the tab lands by.
        const others_before = to;
        var k: usize = 0;
        var x: f32 = 0;
        for (tabs, 0..) |t, i| {
            if (i == from) continue;
            if (k == others_before) break;
            x = xOf(tabs, i, l, opts) + widthOf(t, l, opts) + opts.gap / 2;
            k += 1;
        }
        if (others_before == 0) x = xOf(tabs, if (from == 0) 1 else 0, l, opts);
        _ = c.leaf(.{ .absolute = true, .offset = .{ .x = x - 1.5, .y = 4 }, .width = .{ .px = 3 }, .height = .{ .px = opts.tab_height - 8 }, .radius = 2, .background = c.theme.accent }, .none, "tab-drop-bar");
        if (released) r.moved = .{ .from = from, .to = to };
    }
    // Near an end, the strip scrolls along.
    const edge: f32 = 24;
    if (!outside and !released) {
        if (mouse.x < rr.x + edge) s.scroll_target = @max(0, offset - 12) else if (mouse.x > rr.x + rr.w - edge) s.scroll_target = offset + 12;
    }
    if (released) s.drag = null;
}

fn chevron(c: *ui.Context, s: *State, scroll_id: u64, name: []const u8, dir: f32, view_w: f32, content: f32) void {
    _ = c.open(.{ .padding = .{ .bottom = 4 } }, name);
    defer c.end();
    const at = c.scroll.get(scroll_id) orelse 0;
    const max = @max(0, content - view_w);
    const disabled = (dir < 0 and at <= 0.5) or (dir > 0 and at >= max - 0.5);
    if (common.iconButton(c, name, .{ .size = 24, .icon_size = 14, .tone = .muted, .disabled = disabled }).clicked) {
        const by = @max(192, view_w * 0.65);
        s.scroll_target = std.math.clamp((s.scroll_target orelse at) + dir * by, 0, max);
    }
}

fn revealActive(c: *ui.Context, s: *State, tabs: []const Tab, active: usize, l: Layout, opts: Options, scroll_id: u64, view_w: f32, offset: f32) void {
    defer {
        s.last_active = active;
        s.last_count = tabs.len;
    }
    if (active >= tabs.len or (active == s.last_active and tabs.len == s.last_count)) return;
    if (s.drag != null and s.drag.?.active) return;
    const x = xOf(tabs, active, l, opts);
    const w = widthOf(tabs[active], l, opts);
    var target = offset;
    if (x < offset) target = x else if (x + w > offset + view_w) target = x + w - view_w;
    if (target != offset) {
        s.scroll_target = target;
        c.changed = true;
    }
    _ = scroll_id;
}

/// Moves the strip toward `s.scroll_target`, eased (at once with reduced
/// motion).
fn glide(c: *ui.Context, s: *State, scroll_id: u64, max: f32) void {
    const target = std.math.clamp(s.scroll_target orelse return, 0, max);
    const at = c.scroll.get(scroll_id) orelse 0;
    var next = target;
    if (!ui.motion.reduced(c)) {
        const k = 1 - @exp(-theme.Motion.speed(theme.Motion.base) * @min(c.dt, 0.1));
        next = at + (target - at) * k;
    }
    if (@abs(target - next) < 0.5) {
        next = target;
        s.scroll_target = null;
    } else c.animationFrame();
    c.scroll.put(c.gpa, scroll_id, next) catch {};
}

const testing = std.testing;

test "layout shares the room and overflows at the minimum" {
    const o: Options = .{};
    const a = layout(3, 0, 1000, o);
    try testing.expectEqual(@as(f32, 196), a.tab_width);
    try testing.expect(!a.overflow);
    const b = layout(5, 1, 500, o);
    try testing.expectEqual(@as(f32, 107), b.tab_width);
    const full = layout(20, 0, 500, o);
    try testing.expectEqual(@as(f32, 96), full.tab_width);
    try testing.expect(full.overflow);
}

test "insert index follows the midpoints" {
    const o: Options = .{};
    const tabs = [_]Tab{ .{ .title = "a", .key = 1 }, .{ .title = "b", .key = 2 }, .{ .title = "c", .key = 3 } };
    const l = layout(3, 0, 1000, o);
    try testing.expectEqual(@as(usize, 0), insertIndex(&tabs, 2, 10, l, o));
    try testing.expectEqual(@as(usize, 1), insertIndex(&tabs, 0, 300, l, o));
    try testing.expectEqual(@as(usize, 2), insertIndex(&tabs, 0, 590, l, o));
}

const Demo = struct {
    strip: State = .{},
    tabs: [12]Tab = undefined,
    count: usize = 3,
    active: usize = 0,
    last: Result = .{},
    detached: ?usize = null,

    fn init() Demo {
        var d: Demo = .{};
        const titles = [_][]const u8{ "Documents", "Downloads", "Pictures", "Music", "Videos", "Desktop", "Projects", "src", "build", "tests", "docs", "tools" };
        for (&d.tabs, 0..) |*t, i| t.* = .{ .title = titles[i], .key = i + 1 };
        d.tabs[0].pinned = true;
        d.tabs[0].icon = "home";
        d.tabs[0].tone = .primary;
        return d;
    }

    fn view(d: *Demo, c: *ui.Context) void {
        const r = tabStrip(c, &d.strip, d.tabs[0..d.count], d.active, .{});
        d.last = r;
        if (r.selected) |i| d.active = i;
        if (r.new_tab and d.count < d.tabs.len) {
            d.count += 1;
            d.active = d.count - 1;
        }
        if (r.closed) |i| {
            std.mem.copyForwards(Tab, d.tabs[i .. d.count - 1], d.tabs[i + 1 .. d.count]);
            d.count -= 1;
            d.active = @min(d.active, d.count - 1);
        }
        if (r.unpinned) |i| d.tabs[i].pinned = false;
        if (r.moved) |m| {
            const t = d.tabs[m.from];
            std.mem.copyForwards(Tab, d.tabs[m.from .. d.count - 1], d.tabs[m.from + 1 .. d.count]);
            std.mem.copyBackwards(Tab, d.tabs[m.to + 1 .. d.count], d.tabs[m.to .. d.count - 1]);
            d.tabs[m.to] = t;
        }
        if (r.drag) |dr| if (dr.released and dr.outside) {
            d.detached = dr.index;
        };
    }
};

test "tabs select, close, open and unpin" {
    icons.install();
    var d = Demo.init();
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&d, Demo.view), .{ .width = 900, .height = 60 });
    defer t.deinit();
    try testing.expect(t.hasText("Downloads"));
    try t.clickText("Pictures");
    try testing.expectEqual(@as(usize, 2), d.active);
    // Middle click closes.
    const r = t.findText("Downloads").?;
    t.middleClick(r.x + 4, r.y + 4);
    t.settle(1);
    try testing.expectEqual(@as(usize, 2), d.count);
    try testing.expect(!t.hasText("Downloads"));
    // The "+" button opens a tab.
    var plus: ?ui.Rect = null;
    for (t.ctx.nodes.items) |n| if (n.content == .icon and std.mem.eql(u8, n.content.icon.name, "plus")) {
        plus = t.ctx.rects.get(n.id);
    };
    t.click(plus.?.x + plus.?.w / 2, plus.?.y + plus.?.h / 2);
    try testing.expectEqual(@as(usize, 3), d.count);
    try testing.expectEqual(@as(usize, 2), d.active);
}

test "dragging reorders, and off the strip detaches" {
    icons.install();
    var d = Demo.init();
    d.tabs[0].pinned = false;
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&d, Demo.view), .{ .width = 900, .height = 120 });
    defer t.deinit();
    const a = t.findText("Documents").?;
    const c3 = t.findText("Pictures").?;
    t.drag(a.x + 4, a.y + 4, c3.x + c3.w + 30, c3.y + 4);
    t.settle(1);
    try testing.expectEqualStrings("Downloads", d.tabs[0].title);
    try testing.expectEqualStrings("Documents", d.tabs[2].title);
    // Dragged far below the strip: reported outside on release.
    const b = t.findText("Pictures").?;
    t.drag(b.x + 4, b.y + 4, b.x + 10, b.y + 100);
    t.settle(1);
    try testing.expectEqual(@as(?usize, 1), d.detached);
    try testing.expectEqualStrings("Pictures", d.tabs[1].title);
}

test "overflow scrolls the active tab into view" {
    icons.install();
    var d = Demo.init();
    d.count = 12;
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&d, Demo.view), .{ .width = 600, .height = 60 });
    defer t.deinit();
    d.active = 11;
    t.frame();
    t.settle(2);
    const tools = t.findText("tools") orelse return error.TextNotFound;
    try testing.expect(tools.x + tools.w <= 600);
}

