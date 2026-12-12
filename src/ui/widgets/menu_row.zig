//! VeloFiles' popup menus, for menus myzig's `ui.menu` cannot draw: a
//! surface (popover colour, hairline border, radius 8, min width 176,
//! shadow) and rows with an icon or a coloured dot, a label, a check, a
//! shortcut hint and a submenu arrow; and a segmented pill.
//!
//!     if (menu_row.surface(c, &s.tags_menu, button, .{})) |p| {
//!         defer p.end();
//!         for (tags, 0..) |t, i| if (menu_row.row(c, t.name, .{ .dot = t.color, .checked = has[i] })) s.toggle(i);
//!         menu_row.separator(c);
//!         if (menu_row.row(c, "Clear tags", .{ .icon = "x" })) s.clear();
//!     }
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const theme = @import("../theme.zig");
const icons = @import("../icons.zig");
const common = @import("common.zig");

pub const SurfaceOptions = struct {
    side: ui.overlays.Side = .below,
    min_width: f32 = 176,
    max_width: f32 = 360,
};

/// A popup panel beside `anchor` while `state.open`.
pub fn surface(c: *ui.Context, state: *ui.OverlayState, anchor: ui.Interaction, opts: SurfaceOptions) ?ui.PopoverPanel {
    const p = ui.popover(c, state, anchor, .{ .side = opts.side, .bare = true, .gap = 4, .max_width = opts.max_width }) orelse return null;
    const th = c.theme;
    const st = p.style();
    st.padding = .all(4);
    st.gap = 0;
    st.min_width = opts.min_width;
    st.max_width = opts.max_width;
    st.radius = theme.metrics(c).radius_lg;
    st.background = theme.tokens(c).popover;
    st.border = th.border;
    st.shadow = .{ .color = th.shadow.alpha(1.3), .blur = 16, .y = 6 };
    // Enters from a little above, scaled: 100 ms.
    // The popover fades in from its first frame: scale and slide with it.
    const t = if (ui.motion.reduced(c)) 1 else st.opacity;
    st.transform = ui.Affine.scaling(0.95 + 0.05 * t, 0.95 + 0.05 * t).translate(0, -4 * (1 - t));
    st.transform_origin = .{ .x = 0.5, .y = 0 };
    return p;
}

pub const RowOptions = struct {
    icon: ?[]const u8 = null,
    icon_tone: icons.Tone = .muted,
    /// A coloured dot in place of an icon (a tag).
    dot: ?ui.Color = null,
    /// A check mark at the end (room is kept when false).
    checked: ?bool = null,
    shortcut: []const u8 = "",
    disabled: bool = false,
    /// Destructive: in the danger colour.
    danger: bool = false,
    submenu: bool = false,
    key: ?[]const u8 = null,
};

/// A menu row (28 points); true when chosen.
pub fn row(c: *ui.Context, label: []const u8, opts: RowOptions) bool {
    const th = c.theme;
    const tk = theme.tokens(c);
    const box = c.open(.{ .direction = .row, .width = .fill, .height = .{ .px = theme.metrics(c).popup_row }, .padding = .xy(8, 0), .gap = 8, .align_items = .center, .radius = theme.metrics(c).radius, .control = true }, opts.key);
    defer c.end();
    const it = c.interact(box, .{ .focusable = !opts.disabled, .keys = !opts.disabled });
    const hover = c.animate(it.id, 0, if ((it.hovered or it.focused) and !opts.disabled) 1 else 0, theme.Motion.speed(theme.Motion.instant));
    if (hover > 0.01) c.node(box).style.background = tk.hover.alpha(tk.hover.a * hover);
    const ink = if (opts.disabled) th.muted.alpha(0.6) else if (opts.danger) th.danger else th.text;
    if (opts.dot) |d| {
        _ = c.open(.{ .width = .{ .px = 16 }, .align_items = .center }, null);
        icons.dot(c, d, 10);
        c.end();
    } else if (opts.icon) |ic| {
        icons.icon(c, ic, .{ .size = 14, .frame = 16, .tone = if (opts.danger) .destructive else opts.icon_tone, .color = if (opts.disabled) ink else null });
    }
    _ = c.open(.{ .grow = 1, .clip = true }, null);
    ui.text(c, label, .{ .size = theme.fontSize(c, 13), .color = ink });
    c.end();
    if (opts.shortcut.len > 0) ui.text(c, opts.shortcut, .{ .size = theme.fontSize(c, 11), .color = th.muted });
    if (opts.checked) |on| icons.icon(c, "check", .{ .size = 14, .frame = 16, .color = if (on) th.accentInk() else ui.Color.transparent });
    if (opts.submenu) icons.icon(c, "chevron-right", .{ .size = 12, .tone = .muted });
    c.describe(it.id, .{ .role = .button, .label = label, .disabled = opts.disabled, .checked = if (opts.checked) |on| (if (on) .on else .off) else null });
    if (opts.disabled) return false;
    if (it.clicked) c.changed = true;
    return it.clicked;
}

/// A hairline between groups of rows.
pub fn separator(c: *ui.Context) void {
    _ = c.open(.{ .width = .fill, .padding = .xy(4, 4) }, null);
    _ = c.leaf(.{ .width = .fill, .height = .{ .px = 1 }, .background = c.theme.border }, .none, null);
    c.end();
}

/// A small muted heading inside a menu.
pub fn heading(c: *ui.Context, text: []const u8) void {
    _ = c.open(.{ .width = .fill, .padding = .{ .left = 8, .right = 8, .top = 6, .bottom = 2 } }, null);
    ui.text(c, text, .{ .size = theme.fontSize(c, 11), .weight = .semibold, .color = c.theme.muted });
    c.end();
}

pub const Segment = struct {
    label: []const u8 = "",
    icon: ?[]const u8 = null,
    /// Tooltip (for icon-only segments).
    tip: []const u8 = "",
};

/// A segmented pill: one of `segments` chosen; true when it changed.
pub fn segmented(c: *ui.Context, segments: []const Segment, selected: *usize) bool {
    const th = c.theme;
    const tk = theme.tokens(c);
    _ = c.open(.{ .direction = .row, .padding = .all(2), .gap = 2, .radius = 999, .background = tk.secondary, .border = th.border, .align_items = .center }, null);
    defer c.end();
    var changed = false;
    for (segments, 0..) |seg, i| {
        c.next_key_int = i;
        const on = selected.* == i;
        const box = c.open(.{ .direction = .row, .height = .{ .px = 26 }, .padding = .xy(if (seg.label.len > 0) 12 else 8, 0), .gap = 6, .align_items = .center, .radius = 999, .control = true }, null);
        const it = c.interact(box, .{ .focusable = true, .keys = true });
        const t = c.animate(it.id, 0, if (on) 1 else 0, theme.Motion.speed(theme.Motion.fast));
        const hover = c.animate(it.id, 1, if (it.hovered and !on) 1 else 0, theme.Motion.speed(theme.Motion.fast));
        const n = c.node(box);
        if (t > 0.01) {
            n.style.background = th.surface.alpha(t);
            n.style.shadow = .{ .color = th.shadow.alpha(t), .blur = 3, .y = 1 };
        } else if (hover > 0.01) n.style.background = tk.hover.alpha(tk.hover.a * hover);
        if (it.focused and c.focus_visible) n.style.border = th.ring;
        if (seg.icon) |ic| icons.icon(c, ic, .{ .size = 14, .color = th.muted.mix(th.text, t) });
        if (seg.label.len > 0) ui.text(c, seg.label, .{ .size = theme.fontSize(c, 12), .weight = if (on) .semibold else .medium, .color = th.muted.mix(th.text, t) });
        c.end();
        c.describe(it.id, .{ .role = .radio, .label = if (seg.label.len > 0) seg.label else seg.tip, .checked = if (on) .on else .off });
        if (seg.tip.len > 0) common.tooltip(c, it, seg.tip, "");
        if (it.clicked and !on) {
            selected.* = i;
            changed = true;
            c.changed = true;
        }
    }
    return changed;
}

const testing = std.testing;

const Demo = struct {
    menu: ui.OverlayState = .{},
    chosen: ?usize = null,
    view_mode: usize = 0,

    fn view(d: *Demo, c: *ui.Context) void {
        ui.column(c, .{ .padding = .all(10), .gap = 8 });
        defer ui.end(c);
        _ = segmented(c, &.{ .{ .label = "Details", .icon = "list" }, .{ .label = "Grid", .icon = "layout-grid" }, .{ .icon = "columns-3", .tip = "Columns" } }, &d.view_mode);
        const b = ui.button(c, "Tags", .{});
        if (b.clicked) d.menu.toggle();
        if (surface(c, &d.menu, b, .{})) |p| {
            defer p.end();
            heading(c, "Tags");
            const names = [_][]const u8{ "Red", "Orange", "Yellow" };
            for (names, 0..) |n, i| {
                c.next_key_int = i;
                if (row(c, n, .{ .dot = theme.tag_colors[i], .checked = i == 1 })) {
                    d.chosen = i;
                    d.menu.close();
                }
            }
            separator(c);
            _ = row(c, "Rename", .{ .icon = "pencil", .shortcut = "F2" });
            _ = row(c, "Disabled", .{ .disabled = true });
        }
    }
};

test "menu rows choose; disabled ones do not" {
    icons.install();
    var d: Demo = .{};
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&d, Demo.view), .{ .width = 400, .height = 360 });
    defer t.deinit();
    try t.clickText("Tags");
    t.settle(1);
    try testing.expect(t.hasText("F2"));
    try t.clickText("Disabled");
    try testing.expect(d.chosen == null);
    try t.clickText("Yellow");
    try testing.expectEqual(@as(?usize, 2), d.chosen);
    t.settle(1);
    try testing.expect(!t.hasText("Orange"));
}

test "segmented pill chooses one" {
    icons.install();
    var d: Demo = .{};
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&d, Demo.view), .{ .width = 400, .height = 200 });
    defer t.deinit();
    try t.clickText("Grid");
    try testing.expectEqual(@as(usize, 1), d.view_mode);
}
