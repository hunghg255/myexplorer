//! Pieces the widgets share: text measuring and ellipsis, icon buttons
//! with a hover wash and a tooltip that shows a shortcut.
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const theme = @import("../theme.zig");
const icons = @import("../icons.zig");

/// How wide `s` draws in `style`, in points.
pub fn textWidth(c: *ui.Context, s: []const u8, style: ui.TextStyle) f32 {
    if (s.len == 0) return 0;
    return c.text.caretX(s, style, s.len);
}

/// `s`, or its start and an ellipsis, to fit `max_w` points (in the
/// frame's memory when cut).
pub fn ellipsize(c: *ui.Context, s: []const u8, style: ui.TextStyle, max_w: f32) []const u8 {
    if (max_w <= 0) return "";
    if (textWidth(c, s, style) <= max_w) return s;
    const dots = "…";
    const room = max_w - textWidth(c, dots, style);
    if (room <= 0) return dots;
    // The longest prefix, on a character's boundary, that fits.
    var lo: usize = 0;
    var hi: usize = s.len;
    while (lo < hi) {
        const mid = boundary(s, (lo + hi + 1) / 2);
        if (mid <= lo) break;
        if (c.text.caretX(s, style, mid) <= room) lo = mid else hi = boundaryBefore(s, mid);
    }
    return c.print("{s}{s}", .{ std.mem.trimEnd(u8, s[0..lo], " "), dots });
}

/// The character boundary at or before byte `i`.
fn boundary(s: []const u8, i_in: usize) usize {
    var i = @min(i_in, s.len);
    while (i > 0 and i < s.len and (s[i] & 0xC0) == 0x80) i -= 1;
    return i;
}

fn boundaryBefore(s: []const u8, i: usize) usize {
    if (i == 0) return 0;
    return boundary(s, i - 1);
}

/// A text that ends in an ellipsis when wider than `max_w`.
pub fn fitText(c: *ui.Context, s: []const u8, style: ui.TextStyle, max_w: f32) void {
    ui.text(c, ellipsize(c, s, style, max_w), style);
}

pub const IconButtonOptions = struct {
    /// The button's side.
    size: f32 = 28,
    icon_size: f32 = 16,
    tone: icons.Tone = .default,
    /// A pill (the new-tab button) rather than rounded 6.
    round: bool = false,
    outline: bool = false,
    /// Shown pressed in (a toggle that is on).
    selected: bool = false,
    disabled: bool = false,
    /// Tooltip and accessible label.
    label: []const u8 = "",
    /// Shown by the tooltip ("Ctrl+T").
    shortcut: []const u8 = "",
    key: ?[]const u8 = null,
};

/// A square button showing an icon, with a hover wash, a press that sinks
/// it (scale 0.95) and a tooltip.
pub fn iconButton(c: *ui.Context, name: []const u8, opts: IconButtonOptions) ui.Interaction {
    const th = c.theme;
    const tk = theme.tokens(c);
    const m = theme.metrics(c);
    const box = c.open(.{
        .width = .{ .px = opts.size },
        .height = .{ .px = opts.size },
        .align_items = .center,
        .justify = .center,
        .radius = if (opts.round) opts.size else m.radius,
        .border = if (opts.outline) tk.input_border else null,
        .control = true,
    }, opts.key);
    defer c.end();
    var it = c.interact(box, .{ .focusable = !opts.disabled, .keys = !opts.disabled });
    if (opts.disabled) it.clicked = false;
    const hover = c.animate(it.id, 0, if (it.hovered and !opts.disabled) 1 else 0, theme.Motion.speed(theme.Motion.fast));
    const press = c.animate(it.id, 1, if (it.pressed and !opts.disabled) 1 else 0, theme.Motion.speed(0.15));
    const n = c.node(box);
    if (opts.selected) n.style.background = th.surface_hover;
    if (hover > 0.01) n.style.background = (n.style.background orelse tk.hover.alpha(0)).mix(tk.hover, hover);
    if (press > 0.01) n.style.transform = ui.Affine.scaling(1 - 0.05 * press, 1 - 0.05 * press);
    if (it.focused and c.focus_visible) n.style.border = th.ring;
    icons.icon(c, name, .{ .size = opts.icon_size, .tone = opts.tone, .color = if (opts.disabled) th.muted.alpha(0.5) else null });
    c.describe(it.id, .{ .role = .button, .label = opts.label, .disabled = opts.disabled, .checked = if (opts.selected) .on else null });
    if (opts.label.len > 0) tooltip(c, it, opts.label, opts.shortcut);
    return it;
}

/// A tooltip showing `tip` and, muted after it, a shortcut.
pub fn tooltip(c: *ui.Context, anchor: ui.Interaction, tip: []const u8, shortcut: []const u8) void {
    if (shortcut.len == 0) return ui.tooltip(c, anchor, tip);
    c.describe(anchor.id, .{ .description = tip });
    _ = ui.tooltipBase(c, anchor) orelse return;
    const th = c.theme;
    _ = c.open(.{ .direction = .row, .gap = 8, .align_items = .center }, null);
    ui.text(c, tip, .{ .size = 12, .color = th.background });
    ui.text(c, shortcut, .{ .size = 11, .color = th.background.alpha(0.6) });
    c.end();
    ui.tooltipEnd(c, anchor);
}

/// Whether a press of the secondary button landed on `it` in this event.
pub fn rightClicked(c: *ui.Context, it: ui.Interaction) bool {
    return it.hovered and c.hot == it.id and c.input.right_pressed;
}

/// Whether the middle button went down on `it` (or a box inside it).
pub fn middleClicked(c: *ui.Context, it: ui.Interaction) bool {
    return it.hovered and c.input.middle_pressed;
}

const testing = std.testing;

test "ellipsis fits the width" {
    const S = struct {
        out: []const u8 = "",
        full: f32 = 0,
        fn view(s: *@This(), c: *ui.Context) void {
            s.full = textWidth(c, "Documents and Settings", .{ .size = 12 });
            s.out = ellipsize(c, "Documents and Settings", .{ .size = 12 }, 60);
            fitText(c, "Documents and Settings", .{ .size = 12 }, 60);
            if (iconButton(c, "plus", .{ .label = "New tab", .shortcut = "Ctrl+T" }).clicked) s.full = -1;
        }
    };
    var s: S = .{};
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&s, S.view), .{ .width = 200, .height = 80 });
    defer t.deinit();
    try testing.expect(s.full > 60);
    try testing.expect(std.mem.endsWith(u8, s.out, "…"));
    try testing.expect(s.out.len < "Documents and Settings".len);
    try testing.expect(t.containsText("…"));
}

/// A number kept across frames for box `id` (`ui.overlays.memo`), read.
pub fn memoGet(c: *ui.Context, id: u64, salt: u32, default: f32) f32 {
    return ui.overlays.memo(c, id, salt, default).*;
}

/// Sets a number kept across frames for box `id`.
pub fn memoSet(c: *ui.Context, id: u64, salt: u32, v: f32) void {
    ui.overlays.memo(c, id, salt, v).* = v;
}
