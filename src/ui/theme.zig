//! The app's look: VeloFiles' Fluent neutrals as a myzig `ui.Theme`, plus
//! the semantic tokens myzig's theme has no field for (popover, selection,
//! sidebar, file kinds, git, tags, disktree palettes), metrics, motion and
//! typography. Spec: docs/port/ui-design.md.
//!
//!     s.look = theme.build(.{ .preference = .system, .accent = .blue, .system_dark = myzig.isDark() });
//!     theme.apply(c, &s.look); // first in the view
//!     const tk = theme.tokens(c); // anywhere after
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const Color = ui.Color;

pub const Preference = enum { system, light, dark, dark_gray };
pub const Accent = enum { blue, purple, green, orange, rose, slate };
/// The window material behind the content (`windowBackdrop`).
pub const Backdrop = enum { solid, mica, mica_alt };
pub const Density = enum { normal, compact };

pub const GitColors = struct {
    clean: Color,
    modified: Color,
    added: Color,
    untracked: Color,
    conflict: Color,
    ignored: Color,
    badge_text: Color,
};

/// DiskTree category colours.
pub const Categories = struct {
    folder: Color,
    media: Color,
    code: Color,
    archive: Color,
    document: Color,
    app: Color,
    other: Color,
};

pub const DiskPalette = struct {
    items: [10]Color,
    other: Color,
    /// recent, month, quarter, year, old, ancient.
    ages: [6]Color,
    categories: Categories,
    clear: Color,
};

/// Tag colours, in `tags.*` order: red, orange, yellow, green, blue, purple.
pub const TagColor = enum(u3) { red, orange, yellow, green, blue, purple };
pub const tag_colors = [6]Color{ .hex(0xef4444), .hex(0xf97316), .hex(0xeab308), .hex(0x22c55e), .hex(0x3b82f6), .hex(0xa855f7) };

/// What `ui.Theme` has no field for.
pub const Tokens = struct {
    dark: bool,
    popover: Color,
    /// Selected rows (VeloFiles' `accent` var), per accent.
    selection: Color,
    secondary: Color,
    input_border: Color,
    /// The hover wash (`muted/70`).
    hover: Color,
    sidebar_bg: Color,
    sidebar_accent: Color,
    sidebar_border: Color,
    sidebar_primary: Color,
    sidebar_primary_text: Color,
    sidebar_ring: Color,
    folder: Color,
    code: Color,
    media: Color,
    archive: Color,
    git: GitColors,
    disk: DiskPalette,
    /// A drop target's fill (primary 15%) and border (primary).
    drop_fill: Color,
    drop_border: Color,

    pub fn tag(tk: *const Tokens, t: TagColor) Color {
        _ = tk;
        return tag_colors[@backingInt(t)];
    }
};

/// Sizes in points (ui-design.md section 7). Row heights and icons do not
/// follow the font size.
pub const Metrics = struct {
    radius: f32 = 6,
    radius_lg: f32 = 8,
    title_bar: f32 = 40,
    tab_height: f32 = 32,
    tab_min: f32 = 96,
    tab_max: f32 = 196,
    tab_pinned: f32 = 44,
    tab_gap: f32 = 4,
    address_bar: f32 = 44,
    omnibar: f32 = 32,
    command_bar: f32 = 36,
    pane_header: f32 = 36,
    status_bar: f32 = 28,
    row: f32 = 28,
    header: f32 = 28,
    popup_row: f32 = 28,
    control: f32 = 30,
    file_icon: f32 = 15,
    icon: f32 = 16,
    toolbar_gap: f32 = 4,
    grid_padding: f32 = 12,
    grid_gap: f32 = 8,
    /// Cut and dragged items.
    faded: f32 = 0.45,

    pub fn of(d: Density) Metrics {
        return switch (d) {
            .normal => .{},
            .compact => .{ .row = 24, .file_icon = 14, .grid_padding = 8, .grid_gap = 6 },
        };
    }
};

/// Seconds (ui-design.md section 8).
pub const Motion = struct {
    pub const instant: f32 = 0.12;
    pub const fast: f32 = 0.18;
    pub const base: f32 = 0.24;
    pub const slow: f32 = 0.36;
    pub const popup: f32 = 0.10;

    /// The `c.animate` speed that gets about 95% of the way in `seconds`.
    pub fn speed(seconds: f32) f32 {
        return 3.0 / @max(seconds, 0.01);
    }
};

/// Text sizes follow the font size preference (12..18, base 14).
pub const Typography = struct {
    font_size: f32 = 14,

    pub const xs: f32 = 12;
    pub const sm: f32 = 14;
    pub const base: f32 = 16;
    pub const lg: f32 = 18;
    pub const xl: f32 = 20;
    pub const xxl: f32 = 24;

    /// `px` at the default size 14, at this font size.
    pub fn size(t: Typography, px: f32) f32 {
        return @max(10, px + (t.font_size - 14));
    }

    pub fn lineHeight(t: Typography, px: f32, base_line: f32) f32 {
        const delta = t.font_size - 14;
        return @max(t.size(px) + 3, base_line + @round(delta * 1.35));
    }

    pub fn clamp(px: f32) f32 {
        return std.math.clamp(px, 12, 18);
    }
};

/// The opacity of surfaces over the window material.
pub const Materials = struct {
    background: f32 = 1,
    surface: f32 = 1,
    sidebar: f32 = 1,

    pub fn of(b: Backdrop) Materials {
        return switch (b) {
            .solid => .{},
            .mica, .mica_alt => .{ .background = 0.65, .surface = 0.90, .sidebar = 0.45 },
        };
    }
};

pub const Options = struct {
    preference: Preference = .system,
    accent: Accent = .blue,
    /// The system's appearance (`myzig.isDark()`), for `.system`.
    system_dark: bool = false,
    font_size: f32 = 14,
    backdrop: Backdrop = .solid,
    density: Density = .normal,
};

/// Everything a view draws with.
pub const Active = struct {
    options: Options = .{},
    theme: ui.Theme = ui.Theme.light,
    tokens: Tokens = light_tokens,
    metrics: Metrics = .{},
    type: Typography = .{},
    materials: Materials = .{},
};

const Surface = struct {
    background: u24,
    text: u24,
    card: u24,
    popover: u24,
    secondary: u24,
    muted: u24,
    muted_text: u24,
    border: u24,
    input: u24,
    sidebar: u24,
    sidebar_accent: u24,
    sidebar_border: u24,
};

const light_surface: Surface = .{ .background = 0xf3f3f3, .text = 0x1b1b1b, .card = 0xffffff, .popover = 0xfcfcfc, .secondary = 0xeaeaea, .muted = 0xe8e8e8, .muted_text = 0x5d5d5d, .border = 0xe0e0e0, .input = 0xd6d6d6, .sidebar = 0xf3f3f3, .sidebar_accent = 0xe5e5e5, .sidebar_border = 0xe2e2e2 };
const dark_surface: Surface = .{ .background = 0x1c1c1c, .text = 0xf3f3f3, .card = 0x232323, .popover = 0x2b2b2b, .secondary = 0x2f2f2f, .muted = 0x2d2d2d, .muted_text = 0xa1a1a1, .border = 0x333333, .input = 0x3d3d3d, .sidebar = 0x1c1c1c, .sidebar_accent = 0x2c2c2c, .sidebar_border = 0x2e2e2e };
const dark_gray_surface: Surface = .{ .background = 0x26282c, .text = 0xf0f2f5, .card = 0x2f3237, .popover = 0x383c42, .secondary = 0x3b3f46, .muted = 0x363a40, .muted_text = 0xadb3bc, .border = 0x434850, .input = 0x4d525b, .sidebar = 0x26282c, .sidebar_accent = 0x373b42, .sidebar_border = 0x3e424a };

const AccentSet = struct { primary: u24, primary_text: u24, selection: u24 };
/// [accent][0 light, 1 dark].
const accents = [6][2]AccentSet{
    .{ .{ .primary = 0x0067c0, .primary_text = 0xffffff, .selection = 0xe3eef9 }, .{ .primary = 0x60cdff, .primary_text = 0x000000, .selection = 0x283a4a } },
    .{ .{ .primary = 0x6d28d9, .primary_text = 0xffffff, .selection = 0xede9fe }, .{ .primary = 0xa78bfa, .primary_text = 0x0f0a1a, .selection = 0x352c4a } },
    .{ .{ .primary = 0x15803d, .primary_text = 0xffffff, .selection = 0xdcfce7 }, .{ .primary = 0x4ade80, .primary_text = 0x052e16, .selection = 0x1f3b2c } },
    .{ .{ .primary = 0xc2410c, .primary_text = 0xffffff, .selection = 0xffedd5 }, .{ .primary = 0xfb923c, .primary_text = 0x1c0d04, .selection = 0x452e20 } },
    .{ .{ .primary = 0xbe123c, .primary_text = 0xffffff, .selection = 0xffe4e6 }, .{ .primary = 0xfb7185, .primary_text = 0x1f080d, .selection = 0x45262e } },
    .{ .{ .primary = 0x334155, .primary_text = 0xffffff, .selection = 0xe2e8f0 }, .{ .primary = 0xcbd5e1, .primary_text = 0x0f172a, .selection = 0x363e49 } },
};

/// The accent's swatch colour, for the settings picker.
pub fn swatch(a: Accent, dark: bool) Color {
    return .hex(accents[@backingInt(a)][@intFromBool(dark)].primary);
}

const light_disk: DiskPalette = .{
    .items = hexes(10, .{ 0x2563eb, 0x0d9488, 0x4f46e5, 0xd97706, 0xe11d48, 0x0891b2, 0x7c3aed, 0x059669, 0xea580c, 0xdb2777 }),
    .other = .hex(0x64748b),
    .ages = hexes(6, .{ 0x10b981, 0x06b6d4, 0x3b82f6, 0xf59e0b, 0xea580c, 0xe11d48 }),
    .categories = .{ .folder = .hex(0x3b82f6), .media = .hex(0x0d9488), .code = .hex(0x6366f1), .archive = .hex(0xea580c), .document = .hex(0xca8a04), .app = .hex(0xdb2777), .other = .hex(0x64748b) },
    .clear = .hex(0xf4f5f8),
};
const dark_disk: DiskPalette = .{
    .items = hexes(10, .{ 0x3b82f6, 0x14b8a6, 0x6366f1, 0xf59e0b, 0xf43f5e, 0x06b6d4, 0x8b5cf6, 0x10b981, 0xf97316, 0xec4899 }),
    .other = .hex(0x94a3b8),
    .ages = hexes(6, .{ 0x34d399, 0x22d3ee, 0x60a5fa, 0xfbbf24, 0xfb923c, 0xfb7185 }),
    .categories = .{ .folder = .hex(0x60a5fa), .media = .hex(0x2dd4bf), .code = .hex(0x818cf8), .archive = .hex(0xfb923c), .document = .hex(0xeab308), .app = .hex(0xf472b6), .other = .hex(0x94a3b8) },
    .clear = .hex(0x25272d),
};

fn hexes(comptime n: usize, comptime v: [n]u24) [n]Color {
    var out: [n]Color = undefined;
    for (v, 0..) |x, i| out[i] = .hex(x);
    return out;
}

const light_git: GitColors = .{ .clean = .hex(0x10893e), .modified = .hex(0xd9383a), .added = .hex(0x0f766e), .untracked = .hex(0x0078d4), .conflict = .hex(0xd97706), .ignored = .hex(0x8a8a8a), .badge_text = .white };
const dark_git: GitColors = .{ .clean = .hex(0x2da44e), .modified = .hex(0xef5350), .added = .hex(0x14b8a6), .untracked = .hex(0x3898ff), .conflict = .hex(0xf59e0b), .ignored = .hex(0x6e6e6e), .badge_text = .white };

const light_tokens = makeTokens(.light, .blue);
const dark_tokens = makeTokens(.dark, .blue);

/// Whether `p` shows dark, with the system dark or not.
pub fn isDark(p: Preference, system_dark: bool) bool {
    return switch (p) {
        .system => system_dark,
        .light => false,
        .dark, .dark_gray => true,
    };
}

fn surfaceOf(p: Preference, dark: bool) Surface {
    if (p == .dark_gray) return dark_gray_surface;
    return if (dark) dark_surface else light_surface;
}

fn makeTokens(p: Preference, a: Accent) Tokens {
    const dark = p == .dark or p == .dark_gray;
    const s = surfaceOf(p, dark);
    const acc = accents[@backingInt(a)][@intFromBool(dark)];
    const primary: Color = .hex(acc.primary);
    return .{
        .dark = dark,
        .popover = .hex(s.popover),
        .selection = .hex(acc.selection),
        .secondary = .hex(s.secondary),
        .input_border = .hex(s.input),
        .hover = Color.hex(s.muted).alpha(0.7),
        .sidebar_bg = .hex(s.sidebar),
        .sidebar_accent = .hex(s.sidebar_accent),
        .sidebar_border = .hex(s.sidebar_border),
        .sidebar_primary = primary,
        .sidebar_primary_text = .hex(acc.primary_text),
        .sidebar_ring = primary,
        .folder = if (dark) .hex(0xf5be4f) else .hex(0xd99416),
        .code = if (dark) .hex(0x60a5fa) else .hex(0x2563eb),
        .media = if (dark) .hex(0x2dd4bf) else .hex(0x0d9488),
        .archive = if (dark) .hex(0xfb923c) else .hex(0xc2410c),
        .git = if (dark) dark_git else light_git,
        .disk = if (dark) dark_disk else light_disk,
        .drop_fill = primary.alpha(0.15),
        .drop_border = primary,
    };
}

fn makeTheme(p: Preference, a: Accent, m: Materials) ui.Theme {
    const dark = p == .dark or p == .dark_gray;
    const s = surfaceOf(p, dark);
    const acc = accents[@backingInt(a)][@intFromBool(dark)];
    const primary: Color = .hex(acc.primary);
    const bg: Color = .hex(s.background);
    return .{
        .dark = dark,
        .background = bg.alpha(m.background),
        .surface = Color.hex(s.card).alpha(m.surface),
        .surface_hover = .hex(s.muted),
        .text = .hex(s.text),
        .muted = .hex(s.muted_text),
        .border = .hex(s.border),
        .accent = primary,
        .accent_hover = primary.mix(if (dark) Color.white else Color.black, 0.12),
        .accent_text = .hex(acc.primary_text),
        .track = .hex(s.input),
        .knob = if (dark) .hex(0xf3f3f3) else .white,
        .danger = if (dark) .hex(0xff6b6b) else .hex(0xc42b1c),
        .success = if (dark) .hex(0x6ccb5f) else .hex(0x0f7b0f),
        .warning = if (dark) .hex(0xfce100) else .hex(0x9d5d00),
        .shadow = if (dark) Color.black.alpha(0.45) else Color.black.alpha(0.14),
        .ring = primary,
        .tooltip_delay = 0.5,
    };
}

/// The theme of a set of preferences.
pub fn build(opts: Options) Active {
    const dark = isDark(opts.preference, opts.system_dark);
    const p: Preference = if (opts.preference == .system) (if (dark) .dark else .light) else opts.preference;
    const m = Materials.of(opts.backdrop);
    var tk = makeTokens(p, opts.accent);
    tk.sidebar_bg = tk.sidebar_bg.alpha(m.sidebar);
    tk.popover = tk.popover.alpha(@max(m.surface, 0.96));
    return .{
        .options = opts,
        .theme = makeTheme(p, opts.accent, m),
        .tokens = tk,
        .metrics = .of(opts.density),
        .type = .{ .font_size = Typography.clamp(opts.font_size) },
        .materials = m,
    };
}

/// The look applied last (main thread only), and whether one was.
var current: Active = .{};
var applied = false;
const default_dark: Active = build(.{ .preference = .dark });
const default_light: Active = build(.{ .preference = .light });

/// Makes `a` the frame's look: call it first in the view.
pub fn apply(c: *ui.Context, a: *const Active) void {
    current = a.*;
    applied = true;
    ui.themes.apply(c, a.theme);
}

/// The look the frame is drawn with: the one applied, else the default of
/// the frame's appearance (a view tested without `apply`).
pub fn active(c: *const ui.Context) *const Active {
    if (applied and current.theme.dark == c.theme.dark) return &current;
    return if (c.theme.dark) &default_dark else &default_light;
}

pub fn tokens(c: *const ui.Context) *const Tokens {
    return &active(c).tokens;
}

pub fn metrics(c: *const ui.Context) *const Metrics {
    return &active(c).metrics;
}

/// A text size `px` (at the default 14) at the user's font size.
pub fn fontSize(c: *const ui.Context, px: f32) f32 {
    return active(c).type.size(px);
}

/// Forgets the look applied (tests).
pub fn reset() void {
    applied = false;
    current = .{};
}

const testing = std.testing;

test "presets and accents" {
    const l = build(.{ .preference = .light, .accent = .purple });
    try testing.expect(!l.theme.dark);
    try testing.expectEqual(Color.hex(0x6d28d9), l.theme.accent);
    try testing.expectEqual(Color.hex(0xede9fe), l.tokens.selection);
    try testing.expectEqual(Color.hex(0xf3f3f3), l.theme.background);
    const d = build(.{ .preference = .dark, .accent = .green });
    try testing.expect(d.theme.dark);
    try testing.expectEqual(Color.hex(0x4ade80), d.theme.accent);
    try testing.expectEqual(Color.hex(0x052e16), d.theme.accent_text);
    const g = build(.{ .preference = .dark_gray });
    try testing.expectEqual(Color.hex(0x26282c), g.theme.background);
    try testing.expectEqual(Color.hex(0x383c42), g.tokens.popover);
    try testing.expectEqual(Color.hex(0x60cdff), g.theme.accent);
}

test "system follows the appearance" {
    try testing.expect(build(.{ .system_dark = true }).theme.dark);
    try testing.expect(!build(.{ .system_dark = false }).theme.dark);
    try testing.expect(!build(.{ .preference = .light, .system_dark = true }).theme.dark);
}

test "every preset and accent builds distinct accents" {
    for ([_]Preference{ .light, .dark, .dark_gray }) |p| {
        var seen: [6]Color = undefined;
        for (std.enums.values(Accent), 0..) |a, i| {
            const t = build(.{ .preference = p, .accent = a });
            seen[i] = t.theme.accent;
            try testing.expectEqual(t.theme.accent, t.theme.ring);
            try testing.expectEqual(t.theme.accent, t.tokens.sidebar_primary);
            for (seen[0..i]) |o| try testing.expect(!std.meta.eql(o, t.theme.accent));
        }
    }
}

test "backdrop makes surfaces translucent" {
    const m = build(.{ .preference = .light, .backdrop = .mica });
    try testing.expectApproxEqAbs(@as(f32, 0.65), m.theme.background.a, 0.001);
    try testing.expectApproxEqAbs(@as(f32, 0.90), m.theme.surface.a, 0.001);
    try testing.expectApproxEqAbs(@as(f32, 0.45), m.tokens.sidebar_bg.a, 0.001);
    try testing.expectEqual(@as(f32, 1), build(.{}).theme.background.a);
}

test "metrics, typography and motion" {
    try testing.expectEqual(@as(f32, 24), Metrics.of(.compact).row);
    try testing.expectEqual(@as(f32, 28), Metrics.of(.normal).row);
    const t = build(.{ .font_size = 16 }).type;
    try testing.expectEqual(@as(f32, 16), t.size(14));
    try testing.expectEqual(@as(f32, 14), t.size(12));
    try testing.expectEqual(@as(f32, 18), build(.{ .font_size = 40 }).type.font_size);
    const small: Typography = .{ .font_size = 12 };
    try testing.expectEqual(@as(f32, 10), small.size(11));
    try testing.expectEqual(@as(f32, 21), (Typography{ .font_size = 16 }).lineHeight(14, 18));
    try testing.expect(Motion.speed(Motion.fast) > Motion.speed(Motion.slow));
}

test "tags and palettes" {
    const tk = build(.{ .preference = .light }).tokens;
    try testing.expectEqual(Color.hex(0xeab308), tk.tag(.yellow));
    try testing.expectEqual(Color.hex(0x2563eb), tk.disk.items[0]);
    try testing.expectEqual(Color.hex(0xf472b6), build(.{ .preference = .dark }).tokens.disk.categories.app);
    try testing.expectEqual(swatch(.rose, true), Color.hex(0xfb7185));
}
