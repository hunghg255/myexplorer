//! Settings building blocks (VeloFiles settingsShared.tsx): the context a
//! section draws with (which cards show for the section or the search),
//! cards, grouped rows with an icon, option chips, action buttons, key
//! badges and the keyword matching of "Find a setting".
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const app = @import("../../app/app.zig");
const theme = @import("../theme.zig");
const icons = @import("../icons.zig");
const state = @import("state.zig");
const Services = @import("../../glue/services.zig").Services;
const Win = @import("../../glue/window.zig").Win;
pub const Section = state.Section;

/// Every search token is in the keywords (case-insensitive).
pub fn matches(query: []const u8, keywords: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, query, " \t");
    while (it.next()) |tok| if (std.ascii.findIgnoreCase(keywords, tok) == null) return false;
    return true;
}

pub const Ctx = struct {
    svc: *Services,
    w: *Win,
    st: *state.State,
    /// Cards shown in this frame (the empty state shows at 0).
    shown: usize = 0,

    pub fn prefs(x: *const Ctx) *app.prefs.Prefs {
        return &x.svc.ex.prefs;
    }

    pub fn query(x: *const Ctx) []const u8 {
        return std.mem.trim(u8, x.st.query.text(), " \t");
    }

    /// Whether a card of `sec` with `keywords` shows (and counts it).
    pub fn show(x: *Ctx, sec: Section, keywords: []const u8) bool {
        const q = x.query();
        const on = if (q.len > 0) matches(q, keywords) else x.st.section == sec;
        if (on) x.shown += 1;
        return on;
    }
};

fn fs(c: *ui.Context, px: f32) f32 {
    return theme.fontSize(c, px);
}

/// A card: title and description, a control on the right (drawn by the
/// caller before `body`), then its children until `end`.
pub const Card = struct {
    c: *ui.Context,

    pub fn body(k: Card) void {
        k.c.end();
    }

    pub fn end(k: Card) void {
        k.c.end();
    }
};

pub fn card(c: *ui.Context, title: []const u8, desc: []const u8, key: ?[]const u8) Card {
    const th = c.theme;
    _ = c.open(.{ .width = .fill, .gap = 12, .padding = .all(16), .radius = 12, .border = th.border, .background = th.surface }, key);
    _ = c.open(.{ .direction = .row, .width = .fill, .gap = 16, .align_items = .center }, null);
    _ = c.open(.{ .grow = 1, .gap = 2 }, null);
    ui.text(c, title, .{ .size = fs(c, 13), .weight = .medium, .wrap = true });
    if (desc.len > 0) ui.text(c, desc, .{ .size = fs(c, 12), .color = th.muted, .wrap = true });
    c.end();
    return .{ .c = c };
}

/// A switch; the new value when it was flipped.
pub fn switchControl(c: *ui.Context, value: bool, disabled: bool, label: []const u8) ?bool {
    var v = value;
    _ = c.open(.{ .opacity = if (disabled) 0.5 else 1 }, null);
    const flipped = ui.toggle(c, "", &v);
    c.end();
    _ = label;
    if (disabled or !flipped) return null;
    return v;
}

/// A card with only a switch: the new value when flipped.
pub fn switchCard(c: *ui.Context, title: []const u8, desc: []const u8, value: bool, key: ?[]const u8) ?bool {
    const k = card(c, title, desc, key);
    const r = switchControl(c, value, false, title);
    k.body();
    k.end();
    return r;
}

/// Rows in one bordered group (`SettingGroupRow`s).
pub fn groupBegin(c: *ui.Context, key: ?[]const u8) void {
    const th = c.theme;
    _ = c.open(.{ .width = .fill, .radius = 12, .border = th.border, .background = th.surface, .clip = true }, key);
}

pub fn groupEnd(c: *ui.Context) void {
    c.end();
}

pub const Row = struct {
    c: *ui.Context,
    note: []const u8,
    last: bool,

    /// After the right-side control.
    pub fn end(r: Row) void {
        const c = r.c;
        const th = c.theme;
        c.end(); // the control row
        if (r.note.len > 0) {
            _ = c.open(.{ .width = .fill, .padding = .{ .left = 32 } }, null);
            ui.text(c, r.note, .{ .size = fs(c, 12), .color = th.muted, .wrap = true });
            c.end();
        }
        c.end();
        if (!r.last) _ = c.leaf(.{ .width = .fill, .height = .{ .px = 1 }, .background = th.border.alpha(0.6) }, .none, null);
    }
};

/// A row of a group: icon, title, description; its control follows.
pub fn groupRow(c: *ui.Context, icon: []const u8, title: []const u8, desc: []const u8, note_text: []const u8, last: bool) Row {
    const th = c.theme;
    _ = c.open(.{ .width = .fill, .gap = 6, .padding = .xy(16, 14) }, null);
    _ = c.open(.{ .direction = .row, .width = .fill, .gap = 12, .align_items = .center }, null);
    icons.icon(c, icon, .{ .size = 15, .tone = .muted, .frame = 20 });
    _ = c.open(.{ .grow = 1, .gap = 2 }, null);
    ui.text(c, title, .{ .size = fs(c, 13), .weight = .medium, .wrap = true });
    if (desc.len > 0) ui.text(c, desc, .{ .size = fs(c, 12), .color = th.muted, .wrap = true });
    c.end();
    return .{ .c = c, .note = note_text, .last = last };
}

/// A group row with a switch: the new value when flipped.
pub fn switchRow(c: *ui.Context, icon: []const u8, title: []const u8, desc: []const u8, note_text: []const u8, value: bool, disabled: bool, last: bool) ?bool {
    const r = groupRow(c, icon, title, desc, note_text, last);
    const v = switchControl(c, value, disabled, title);
    r.end();
    return v;
}

pub const Chip = struct { label: []const u8, icon: []const u8 = "" };

/// Option chips sharing a row (`OptionChip`): the index clicked.
pub fn chips(c: *ui.Context, items: []const Chip, selected: ?usize, key: ?[]const u8) ?usize {
    const th = c.theme;
    const tk = theme.tokens(c);
    var out: ?usize = null;
    _ = c.open(.{ .direction = .row, .width = .fill, .gap = 8 }, key);
    for (items, 0..) |it, i| {
        c.next_key_int = i;
        const on = selected == i;
        const box = c.open(.{ .direction = .row, .grow = 1, .width = .fill, .height = .{ .px = 32 }, .padding = .xy(10, 0), .gap = 6, .align_items = .center, .justify = .center, .radius = theme.metrics(c).radius, .border = if (on) th.accent else th.border, .background = if (on) tk.selection else null, .control = true }, null);
        const ia = c.interact(box, .{ .focusable = true, .keys = true });
        if (!on and ia.hovered) c.node(box).style.background = th.surface_hover;
        if (it.icon.len > 0) icons.icon(c, if (on) "check" else it.icon, .{ .size = 13, .tone = if (on) .primary else .muted });
        ui.text(c, it.label, .{ .size = fs(c, 12), .weight = if (on) .semibold else .regular, .color = if (on) th.text else th.muted });
        c.end();
        c.describe(ia.id, .{ .role = .button, .label = it.label, .selected = on });
        if (ia.clicked) out = i;
    }
    c.end();
    return out;
}

/// The chip index of an enum value, and back.
pub fn enumChips(comptime E: type, c: *ui.Context, labels: []const Chip, value: E, key: ?[]const u8) ?E {
    const i = chips(c, labels, @backingInt(value), key) orelse return null;
    return @fromBackingInt(@as(std.meta.BackingInt(E), @intCast(i)));
}

pub const ButtonTone = enum { normal, primary, danger };

/// An outlined action button with an icon (`h-8` buttons of the cards).
pub fn action(c: *ui.Context, icon: []const u8, label: []const u8, tone: ButtonTone, disabled: bool, key: ?[]const u8) bool {
    const th = c.theme;
    const tk = theme.tokens(c);
    const box = c.open(.{ .direction = .row, .height = .{ .px = 32 }, .min_width = 120, .padding = .xy(12, 0), .gap = 6, .align_items = .center, .justify = .center, .radius = theme.metrics(c).radius, .border = if (tone == .primary) th.accent.alpha(0.4) else th.border, .background = if (tone == .primary) tk.selection else th.surface, .opacity = if (disabled) 0.5 else 1, .control = true }, key);
    const it = c.interact(box, .{ .focusable = !disabled, .keys = !disabled });
    if (!disabled and it.hovered) c.node(box).style.background = if (tone == .primary) th.accent.alpha(0.15) else th.surface_hover;
    icons.icon(c, icon, .{ .size = 13, .tone = switch (tone) {
        .normal => .muted,
        .primary => .primary,
        .danger => .destructive,
    } });
    ui.text(c, label, .{ .size = fs(c, 12), .weight = if (tone == .primary) .medium else .regular, .color = if (tone == .primary) th.accentInk() else th.text });
    c.end();
    c.describe(it.id, .{ .role = .button, .label = label, .disabled = disabled });
    return it.clicked and !disabled;
}

/// A key chip ("Ctrl+K") or a small status badge.
pub fn badge(c: *ui.Context, text: []const u8) void {
    const th = c.theme;
    _ = c.open(.{ .padding = .xy(8, 2), .radius = 6, .border = th.border, .background = theme.tokens(c).secondary }, null);
    ui.text(c, text, .{ .size = fs(c, 11), .weight = .medium, .color = th.muted });
    c.end();
}

/// A muted line of text.
pub fn note(c: *ui.Context, text: []const u8) void {
    ui.text(c, text, .{ .size = fs(c, 12), .color = c.theme.muted, .wrap = true });
}

/// A row of label and value (About's environment rows).
pub fn infoRow(c: *ui.Context, label: []const u8, value: []const u8, last: bool) void {
    const th = c.theme;
    _ = c.open(.{ .direction = .row, .width = .fill, .gap = 16, .padding = .{ .top = 6, .bottom = 6 } }, null);
    ui.text(c, label, .{ .size = fs(c, 12), .color = th.muted });
    _ = c.leaf(.{ .grow = 1 }, .none, null);
    _ = c.open(.{ .selectable = true }, null);
    ui.text(c, value, .{ .size = fs(c, 12), .weight = .medium });
    c.end();
    c.end();
    if (!last) _ = c.leaf(.{ .width = .fill, .height = .{ .px = 1 }, .background = th.border.alpha(0.5) }, .none, null);
}

test "keyword matching takes every token" {
    try std.testing.expect(matches("dark theme", "appearance theme dark light"));
    try std.testing.expect(matches("DARK", "appearance theme dark light"));
    try std.testing.expect(!matches("dark font", "appearance theme dark light"));
    try std.testing.expect(matches("", "x"));
}
