//! The address bar's breadcrumb: path segments packed into the width
//! (VeloFiles' `computeBreadcrumbLayout`: the current folder always shows,
//! ancestors right to left, the rest in a "…" menu), a chevron after each
//! segment opening a menu of folders the caller lists, and a click on the
//! empty part (or `State.startEdit`, Ctrl+L) turning it into a text field
//! with suggestions the caller supplies (`breadcrumb_edit.zig`).
//!
//!     const r = breadcrumb.breadcrumb(c, &s.crumbs, segments, .{ .edit_text = path, .suggestions = s.sugg, .menu_items = s.siblings });
//!     if (r.navigate) |i| s.goTo(segments[i].path);
//!     if (r.chevron_open) |i| s.loadSiblings(segments[i].path);
//!     if (r.text_changed) s.refreshSuggestions(s.crumbs.text());
//!     if (r.commit) |text| s.goToTyped(text);
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const theme = @import("../theme.zig");
const icons = @import("../icons.zig");
const common = @import("common.zig");
pub const edit = @import("breadcrumb_edit.zig");

pub const Suggestion = edit.Suggestion;

pub const Segment = struct {
    label: []const u8,
    /// An icon before the label (a drive's hard-drive, a tag's dot).
    icon: ?[]const u8 = null,
};

/// An item of a chevron's menu (a sibling or child folder).
pub const MenuItem = struct {
    label: []const u8,
    icon: []const u8 = "folder",
};

pub const State = struct {
    editing: bool = false,
    buffer: ui.TextBuffer = .{},
    /// Focus the field and select its text in the next frame.
    focus_pending: bool = false,
    /// Frames since editing began (blur ends editing after the first).
    edit_frames: u32 = 0,
    highlight: ?usize = null,
    overflow_menu: ui.Menu = .{},
    chevron_menu: ui.Menu = .{},
    chevron_for: ?usize = null,
    /// The suggestions popup's id, as last built.
    popup_id: u64 = 0,

    /// Turns the breadcrumb into a field holding `text`, all selected.
    pub fn startEdit(s: *State, initial: []const u8) void {
        s.editing = true;
        s.buffer.set(initial);
        s.buffer.select(0, s.buffer.len);
        s.focus_pending = true;
        s.edit_frames = 0;
        s.highlight = null;
    }

    pub fn stopEdit(s: *State) void {
        s.editing = false;
        s.highlight = null;
    }

    pub fn text(s: *const State) []const u8 {
        return s.buffer.text();
    }
};

pub const Options = struct {
    height: f32 = 32,
    width: ui.Length = .fill,
    /// The button before the segments (null: none).
    home_icon: ?[]const u8 = "home",
    /// What the field starts with (the full path).
    edit_text: []const u8 = "",
    placeholder: []const u8 = "",
    /// The field's suggestions (folders and drives), shown below it.
    suggestions: []const Suggestion = &.{},
    suggestions_header: []const u8 = "",
    suggestions_hint: []const u8 = "",
    /// The chevron menu's items, for `State.chevron_for`.
    menu_items: []const MenuItem = &.{},
    home_label: []const u8 = "Home",
    overflow_label: []const u8 = "Show hidden path segments",
};

pub const Result = struct {
    /// A segment (visible or from the "…" menu) was chosen.
    navigate: ?usize = null,
    home: bool = false,
    /// A chevron opened: list the folders of this segment in
    /// `Options.menu_items`.
    chevron_open: ?usize = null,
    /// An item of the chevron menu, of segment `chevron_for`.
    menu_pick: ?usize = null,
    menu_segment: usize = 0,
    started_edit: bool = false,
    /// Enter: the text (or the highlighted suggestion's path).
    commit: ?[]const u8 = null,
    cancelled: bool = false,
    text_changed: bool = false,
    /// Tab asked to complete: the app fills the field.
    complete: bool = false,
};

pub const chevron_w: f32 = 16;
pub const button_pad: f32 = 18;
pub const overflow_w: f32 = 36;
pub const edit_reserve: f32 = 36;

pub const Fit = struct {
    /// Segments before this one go to the overflow menu.
    first_visible: usize,
    ancestor_max: f32,
    current_max: f32,
};

/// VeloFiles' layout of `widths` (natural text widths) in `container`
/// points.
pub fn fit(widths: []const f32, container: f32) Fit {
    if (widths.len == 0) return .{ .first_visible = 0, .ancestor_max = 0, .current_max = 0 };
    const budget = @max(120, (if (container > 0) container else 520) - edit_reserve);
    const ancestor_max = @min(148, @max(64, @floor(budget * 0.34)));
    const current_max = @min(220, @max(88, @floor(budget * 0.52)));
    const last = widths.len - 1;
    const cost = struct {
        fn of(w: []const f32, i: usize, am: f32, cm: f32) f32 {
            const cap = if (i == w.len - 1) cm else am;
            return chevron_w + button_pad + @min(@ceil(w[i]), cap);
        }
    }.of;
    var first = last;
    var used = cost(widths, last, ancestor_max, current_max);
    var i = last;
    while (i > 0) {
        i -= 1;
        const c = cost(widths, i, ancestor_max, current_max);
        const reserve: f32 = if (i > 0) overflow_w else 0;
        if (used + c + reserve <= budget) {
            used += c;
            first = i;
        } else break;
    }
    const hidden_w: f32 = if (first > 0) overflow_w else 0;
    const non_current = hidden_w + (used - @min(@ceil(widths[last]), current_max));
    const remaining = @max(64, budget - non_current);
    return .{ .first_visible = first, .ancestor_max = ancestor_max, .current_max = @min(@max(current_max, remaining), remaining) };
}

pub fn breadcrumb(c: *ui.Context, s: *State, segments: []const Segment, opts: Options) Result {
    const th = c.theme;
    const tk = theme.tokens(c);
    var r: Result = .{};
    const pill = c.open(.{ .direction = .row, .width = opts.width, .height = .{ .px = opts.height }, .padding = .xy(4, 0), .gap = 0, .align_items = .center, .radius = opts.height, .background = th.surface, .border = tk.input_border, .clip = true }, "crumbs");
    defer c.end();
    const pill_it = c.interact(pill, .{});
    if (s.editing) {
        c.node(pill).style.border = th.ring;
        c.node(pill).style.border_width = 1.5;
        edit.field(c, s, opts, pill_it, &r);
        return r;
    }
    if (opts.home_icon) |h| {
        if (common.iconButton(c, h, .{ .size = 26, .icon_size = 14, .round = true, .tone = .muted, .label = opts.home_label, .key = "home" }).clicked) r.home = true;
    }
    const style: ui.TextStyle = .{ .size = theme.fontSize(c, 12), .weight = .medium };
    const room = if (pill_it.rect) |pr| pr.w - 8 - (if (opts.home_icon != null) @as(f32, 26) else 0) else 520;
    var widths_buf: [64]f32 = undefined;
    const n = @min(segments.len, widths_buf.len);
    // The current segment is measured as drawn: semibold (wider than medium,
    // a lot with fonts that synthesize bold).
    var current_style = style;
    current_style.weight = .semibold;
    for (segments[0..n], 0..) |seg, i| widths_buf[i] = common.textWidth(c, seg.label, if (i == n - 1) current_style else style) + (if (seg.icon != null) @as(f32, 18) else 0);
    const f = fit(widths_buf[0..n], room + edit_reserve);
    if (f.first_visible > 0) overflowButton(c, s, segments[0..f.first_visible], opts, &r);
    for (segments[f.first_visible..n], f.first_visible..) |seg, i| {
        const current = i == n - 1;
        c.next_key_int = i;
        segmentButton(c, seg, current, if (current) f.current_max else f.ancestor_max, style, i, &r);
        chevron(c, s, i, opts, &r);
    }
    // The empty rest edits the path.
    _ = c.leaf(.{ .grow = 1, .height = .fill }, .none, "crumbs-rest");
    if (pill_it.clicked and c.hot == pill_it.id) {
        s.startEdit(opts.edit_text);
        r.started_edit = true;
        c.changed = true;
    }
    return r;
}

fn segmentButton(c: *ui.Context, seg: Segment, current: bool, max_w: f32, style: ui.TextStyle, i: usize, r: *Result) void {
    const th = c.theme;
    const box = c.open(.{ .direction = .row, .height = .{ .px = 24 }, .padding = .xy(9, 0), .gap = 4, .align_items = .center, .radius = theme.metrics(c).radius, .control = true }, null);
    defer c.end();
    const it = c.interact(box, .{ .focusable = true, .keys = true });
    const hover = c.animate(it.id, 0, if (it.hovered) 1 else 0, theme.Motion.speed(theme.Motion.fast));
    if (hover > 0.01) c.node(box).style.background = theme.tokens(c).hover.alpha(hover * 0.9);
    if (it.focused and c.focus_visible) c.node(box).style.border = th.ring;
    if (seg.icon) |ic| icons.icon(c, ic, .{ .size = 14, .tone = .muted });
    var st = style;
    st.color = if (current) th.text else th.muted;
    if (current) st.weight = .semibold;
    common.fitText(c, seg.label, st, max_w);
    if (it.clicked) {
        r.navigate = i;
        c.changed = true;
    }
    c.describe(it.id, .{ .role = .button, .label = seg.label });
}

fn chevron(c: *ui.Context, s: *State, i: usize, opts: Options, r: *Result) void {
    const box = c.open(.{ .width = .{ .px = chevron_w }, .height = .{ .px = 24 }, .align_items = .center, .justify = .center, .radius = 4, .control = true }, null);
    const it = c.interact(box, .{ .focusable = true, .keys = true });
    const open = s.chevron_for == i and s.chevron_menu.isOpen();
    const hover = c.animate(it.id, 0, if (it.hovered or open) 1 else 0, theme.Motion.speed(theme.Motion.fast));
    if (hover > 0.01) c.node(box).style.background = theme.tokens(c).hover.alpha(hover * 0.9);
    icons.icon(c, if (open) "chevron-down" else "chevron-right", .{ .size = 12, .tone = .muted });
    c.end();
    if (it.clicked) {
        s.chevron_for = i;
        if (it.rect) |rect| s.chevron_menu.openBelow(rect);
        r.chevron_open = i;
        c.changed = true;
    }
    if (s.chevron_for != i) return;
    if (ui.menu(c, &s.chevron_menu)) |m| {
        defer m.end();
        for (opts.menu_items, 0..) |item, k| {
            if (m.item(item.label, .{ .icon = item.icon })) {
                r.menu_pick = k;
                r.menu_segment = i;
            }
        }
    }
}

fn overflowButton(c: *ui.Context, s: *State, hidden: []const Segment, opts: Options, r: *Result) void {
    const it = common.iconButton(c, "more-horizontal", .{ .size = 26, .icon_size = 14, .tone = .muted, .label = opts.overflow_label, .key = "crumbs-more" });
    if (it.clicked) if (it.rect) |rect| s.overflow_menu.openBelow(rect);
    if (ui.menu(c, &s.overflow_menu)) |m| {
        defer m.end();
        var i = hidden.len;
        // Nearest ancestor first, as Explorer lists them.
        while (i > 0) {
            i -= 1;
            if (m.item(hidden[i].label, .{ .icon = hidden[i].icon orelse "folder" })) r.navigate = i;
        }
    }
}

const testing = std.testing;

test "fit keeps the current folder and packs ancestors right to left" {
    const w = [_]f32{ 60, 80, 70, 90, 100 };
    const wide = fit(&w, 1000);
    try testing.expectEqual(@as(usize, 0), wide.first_visible);
    const narrow = fit(&w, 400);
    try testing.expectEqual(@as(usize, 3), narrow.first_visible);
    const tiny = fit(&w, 100);
    try testing.expectEqual(@as(usize, 4), tiny.first_visible);
    try testing.expectEqual(@as(f32, 64), tiny.ancestor_max);
    try testing.expectEqual(@as(f32, 64), tiny.current_max);
}
