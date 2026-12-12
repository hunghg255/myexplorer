//! Settings > Appearance: display language, theme preset, accent colour,
//! window material, typography (bundled / system / an installed font with
//! a filtered picker; the size stepper, presets, Reset and a live preview)
//! and the file icon style.
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const app = @import("../../app/app.zig");
const theme = @import("../theme.zig");
const icons = @import("../icons.zig");
const common = @import("../widgets/common.zig");
const L = @import("../../i18n/i18n.zig").L;
const w_ = @import("widgets.zig");
const P = app.prefs;

pub const kw_language = "appearance language display english chinese 简体中文 locale system";
pub const kw_theme = "appearance theme light dark gray system mode";
pub const kw_accent = "appearance accent colour color blue purple green orange rose slate highlight";
pub const kw_backdrop = "appearance window material mica alt solid backdrop transparency wallpaper";
pub const kw_font = "appearance font typography size family noto sans installed system text scale";
pub const kw_icons = "appearance file icons lucide windows system shell";

pub fn draw(x: *w_.Ctx, c: *ui.Context) void {
    const p = x.prefs();
    if (x.show(.appearance, kw_language)) {
        const k = w_.card(c, L.settings.text(.language_title), L.settings.text(.language_desc), "settings-language");
        k.body();
        const items = [_]w_.Chip{
            .{ .label = L.settings.text(.language_system), .icon = "monitor" },
            .{ .label = L.settings.text(.language_en), .icon = "languages" },
            .{ .label = L.settings.text(.language_zhCN), .icon = "languages" },
        };
        if (w_.enumChips(P.Language, c, &items, p.language, null)) |v| {
            p.set(.language, v);
            x.svc.settings.sync();
        }
        k.end();
    }
    if (x.show(.appearance, kw_theme)) {
        const k = w_.card(c, L.settings.text(.theme_title), L.settings.text(.theme_desc), "settings-theme");
        k.body();
        const items = [_]w_.Chip{
            .{ .label = L.settings.text(.theme_system), .icon = "monitor" },
            .{ .label = L.settings.text(.theme_light), .icon = "sun" },
            .{ .label = L.settings.text(.theme_dark), .icon = "moon" },
            .{ .label = L.settings.text(.theme_darkGray), .icon = "cloud-moon" },
        };
        if (w_.enumChips(P.Theme, c, &items, p.theme, null)) |v| p.set(.theme, v);
        k.end();
    }
    if (x.show(.appearance, kw_accent)) accent(x, c);
    if (x.show(.appearance, kw_backdrop)) {
        const k = w_.card(c, L.settings.text(.backdrop_title), L.settings.text(.backdrop_desc), "settings-backdrop");
        k.body();
        const items = [_]w_.Chip{
            .{ .label = L.settings.text(.backdrop_mica), .icon = "app-window" },
            .{ .label = L.settings.text(.backdrop_micaAlt), .icon = "panels-top-left" },
            .{ .label = L.settings.text(.backdrop_solid), .icon = "square" },
        };
        // Mica tints the whole window, Mica Alt the title bar and sidebar.
        const order = [_]P.Backdrop{ .window, .sidebar, .none };
        const sel = std.mem.findScalar(P.Backdrop, &order, p.window_backdrop);
        if (w_.chips(c, &items, sel, null)) |i| p.set(.window_backdrop, order[i]);
        k.end();
    }
    if (x.show(.appearance, kw_font)) typography(x, c);
    if (x.show(.appearance, kw_icons)) {
        const k = w_.card(c, L.settings.text(.icons_title), L.settings.text(.icons_desc), "settings-icons");
        k.body();
        const items = [_]w_.Chip{ .{ .label = L.settings.text(.icons_lucide), .icon = "shapes" }, .{ .label = L.settings.text(.icons_system), .icon = "app-window" } };
        if (w_.enumChips(P.IconStyle, c, &items, p.icon_style, null)) |v| p.set(.icon_style, v);
        k.end();
    }
}

fn accent(x: *w_.Ctx, c: *ui.Context) void {
    const p = x.prefs();
    const k = w_.card(c, L.settings.text(.accent_title), L.settings.text(.accent_desc), "settings-accent");
    _ = c.open(.{ .direction = .row, .gap = 10, .align_items = .center }, null);
    const dark = theme.tokens(c).dark;
    for (std.enums.values(P.Accent), 0..) |a, i| {
        c.next_key_int = i;
        const on = p.accent == a;
        const col = theme.swatch(@fromBackingInt(@backingInt(a)), dark);
        const box = c.open(.{ .width = .{ .px = 28 }, .height = .{ .px = 28 }, .radius = 14, .padding = .all(3), .border = if (on) col else c.theme.border, .border_width = if (on) 2 else 1, .control = true, .align_items = .center, .justify = .center }, null);
        const it = c.interact(box, .{ .focusable = true, .keys = true });
        _ = c.open(.{ .width = .fill, .height = .fill, .radius = 11, .background = col, .align_items = .center, .justify = .center }, null);
        if (on) icons.icon(c, "check", .{ .size = 12, .tone = .primary_text });
        c.end();
        c.end();
        const label = accentLabel(a);
        common.tooltip(c, it, label, "");
        c.describe(it.id, .{ .role = .radio, .label = L.settings.t(c, .accent_optionA11y, .{ .label = label }), .selected = on });
        if (it.clicked) p.set(.accent, a);
    }
    c.end();
    k.body();
    k.end();
}

pub fn accentLabel(a: P.Accent) []const u8 {
    return switch (a) {
        .blue => L.accents.text(.blue),
        .purple => L.accents.text(.purple),
        .green => L.accents.text(.green),
        .orange => L.accents.text(.orange),
        .rose => L.accents.text(.rose),
        .slate => L.accents.text(.slate),
    };
}

fn typography(x: *w_.Ctx, c: *ui.Context) void {
    const p = x.prefs();
    const st = &x.svc.settings;
    const v = x.st;
    const k = w_.card(c, L.settings.text(.typography_title), L.settings.text(.typography_desc), "settings-typography");
    if (w_.action(c, "rotate-ccw", L.settings.text(.typography_reset), .normal, p.font_size == P.default_font_size and std.mem.eql(u8, p.font_family, P.bundled_font), "settings-font-reset")) {
        p.resetTypography() catch {};
        v.fonts_open = false;
    }
    k.body();
    // Family.
    ui.text(c, L.settings.text(.typography_fontFamily), .{ .size = theme.fontSize(c, 12), .weight = .medium, .color = c.theme.muted });
    const bundled = std.mem.eql(u8, p.font_family, P.bundled_font);
    const system = std.mem.eql(u8, p.font_family, "system");
    const installed_label: []const u8 = if (!bundled and !system) p.font_family else L.settings.text(.typography_browseSystemFonts);
    const items = [_]w_.Chip{
        .{ .label = L.settings.text(.typography_bundled), .icon = "type" },
        .{ .label = L.settings.text(.typography_systemDefault), .icon = "monitor" },
        .{ .label = installed_label, .icon = "list" },
    };
    const sel: usize = if (bundled) 0 else if (system) 1 else 2;
    if (w_.chips(c, &items, if (v.fonts_open and sel != 2) null else sel, "settings-font-family")) |i| switch (i) {
        0 => {
            p.setFontFamily(P.bundled_font) catch {};
            v.fonts_open = false;
        },
        1 => {
            p.setFontFamily("system") catch {};
            v.fonts_open = false;
        },
        else => {
            v.fonts_open = !v.fonts_open;
            if (v.fonts_open) st.loadFonts(false);
        },
    };
    if (v.fonts_open) picker(x, c);
    // Size.
    ui.text(c, L.settings.text(.typography_fontSize), .{ .size = theme.fontSize(c, 12), .weight = .medium, .color = c.theme.muted });
    _ = c.open(.{ .direction = .row, .width = .fill, .gap = 12, .align_items = .center }, "settings-font-size");
    if (common.iconButton(c, "minus", .{ .size = 28, .icon_size = 14, .label = L.settings.text(.typography_decreaseSize) }).clicked) p.setFontSize(@as(f64, @floatFromInt(p.font_size)) - 1);
    _ = c.open(.{ .width = .{ .px = 48 }, .align_items = .center }, null);
    ui.text(c, c.print("{d}px", .{p.font_size}), .{ .size = theme.fontSize(c, 13), .weight = .semibold });
    c.end();
    if (common.iconButton(c, "plus", .{ .size = 28, .icon_size = 14, .label = L.settings.text(.typography_increaseSize) }).clicked) p.setFontSize(@as(f64, @floatFromInt(p.font_size)) + 1);
    _ = c.leaf(.{ .width = .{ .px = 8 } }, .none, null);
    for (P.font_size_presets, 0..) |size, i| {
        c.next_key_int = i;
        const on = p.font_size == size;
        const box = c.open(.{ .direction = .row, .height = .{ .px = 26 }, .padding = .xy(8, 0), .gap = 4, .align_items = .center, .radius = 13, .border = if (on) c.theme.accent else c.theme.border, .background = if (on) theme.tokens(c).selection else null, .control = true }, null);
        const it = c.interact(box, .{ .focusable = true, .keys = true });
        ui.text(c, c.print("{d}", .{size}), .{ .size = theme.fontSize(c, 12), .weight = if (on) .semibold else .regular });
        if (size == P.default_font_size) ui.text(c, L.settings.text(.typography_sizeDefaultBadge), .{ .size = theme.fontSize(c, 10), .color = c.theme.muted });
        c.end();
        c.describe(it.id, .{ .role = .button, .label = L.settings.t(c, .typography_sizePresetA11y, .{ .size = c.print("{d}", .{size}) }), .selected = on });
        if (it.clicked) p.setFontSize(@floatFromInt(size));
    }
    c.end();
    // Preview.
    _ = c.open(.{ .width = .fill, .gap = 4, .padding = .all(12), .radius = 8, .background = theme.tokens(c).secondary }, "settings-font-preview");
    ui.text(c, L.settings.text(.typography_previewHeading), .{ .size = theme.fontSize(c, 15), .weight = .semibold });
    ui.text(c, L.settings.text(.typography_previewSample), .{ .size = theme.fontSize(c, 13), .color = c.theme.muted, .wrap = true });
    c.end();
    k.end();
}

/// The installed-font list with its filter and refresh.
fn picker(x: *w_.Ctx, c: *ui.Context) void {
    const p = x.prefs();
    const st = &x.svc.settings;
    const v = x.st;
    const th = c.theme;
    _ = c.open(.{ .width = .fill, .gap = 8, .padding = .all(10), .radius = 8, .border = th.border, .background = th.surface }, "settings-font-picker");
    _ = c.open(.{ .direction = .row, .width = .fill, .gap = 8, .align_items = .center }, null);
    _ = c.open(.{ .grow = 1 }, "settings-font-filter");
    _ = ui.textField(c, &v.font_filter, .{ .width = .fill, .size = theme.fontSize(c, 12), .placeholder = L.settings.text(.typography_searchPlaceholder), .label = L.settings.text(.typography_searchPlaceholder) });
    c.end();
    if (st.fonts_loaded) w_.note(c, L.settings.t(c, .typography_fontCount, .{ .count = c.print("{d}", .{st.fonts.len}) }));
    if (common.iconButton(c, "refresh-cw", .{ .size = 28, .icon_size = 14, .label = L.settings.text(.typography_refreshFonts) }).clicked) st.loadFonts(true);
    c.end();
    if (st.fonts_loading) {
        _ = c.open(.{ .direction = .row, .gap = 8, .align_items = .center, .padding = .all(8) }, null);
        ui.spinner(c, .{ .size = 14 });
        w_.note(c, L.settings.text(.typography_loadingFonts));
        c.end();
    } else {
        const q = std.mem.trim(u8, v.font_filter.text(), " ");
        _ = c.open(.{ .width = .fill, .max_height = 220, .scroll = true, .gap = 1 }, "settings-font-list");
        var n: usize = 0;
        for (st.fonts, 0..) |f, i| {
            if (q.len > 0 and std.ascii.findIgnoreCase(f, q) == null) continue;
            n += 1;
            c.next_key_int = i;
            const on = std.mem.eql(u8, p.font_family, f);
            const box = c.open(.{ .direction = .row, .width = .fill, .height = .{ .px = 28 }, .padding = .xy(8, 0), .gap = 8, .align_items = .center, .radius = 6, .background = if (on) theme.tokens(c).selection else null, .control = true }, null);
            const it = c.interact(box, .{ .focusable = true, .keys = true });
            if (!on and it.hovered) c.node(box).style.background = theme.tokens(c).hover;
            ui.text(c, f, .{ .size = theme.fontSize(c, 13), .family = f });
            _ = c.leaf(.{ .grow = 1 }, .none, null);
            if (on) icons.icon(c, "check", .{ .size = 13, .tone = .primary });
            c.end();
            c.describe(it.id, .{ .role = .list_item, .label = f, .selected = on });
            if (it.clicked) p.setFontFamily(f) catch {};
        }
        if (n == 0 and st.fonts_loaded) w_.note(c, L.settings.t(c, .typography_noMatchingFonts, .{ .query = q }));
        c.end();
    }
    c.end();
}
