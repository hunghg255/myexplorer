//! Settings (VeloFiles SettingsView, `settings://`, `settings-view`): the
//! header with "Find a setting", the section nav (`settings-nav-<id>`) and
//! the canvas with the active section's cards, or every card whose
//! keywords match the query. The cards live in the section files; their
//! effects outside the prefs go through glue/settings_glue.zig.
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const theme = @import("../theme.zig");
const icons = @import("../icons.zig");
const common = @import("../widgets/common.zig");
const L = @import("../../i18n/i18n.zig").L;
const Services = @import("../../glue/services.zig").Services;
const Win = @import("../../glue/window.zig").Win;
const w_ = @import("widgets.zig");
const general = @import("general.zig");
const appearance = @import("appearance.zig");
const files = @import("files.zig");
const tools = @import("tools.zig");
const git = @import("git.zig");
const about = @import("about.zig");
pub const state = @import("state.zig");
pub const Section = state.Section;

pub const nav_width = 208;
pub const canvas_max = 740;

pub fn title(sec: Section) []const u8 {
    return switch (sec) {
        .general => L.settings.text(.sections_general),
        .appearance => L.settings.text(.sections_appearance),
        .files => L.settings.text(.sections_files),
        .shortcuts => L.settings.text(.sections_shortcuts),
        .launcher => L.settings.text(.sections_launcher),
        .disktree => L.settings.text(.sections_disktree),
        .git => L.settings.text(.sections_git),
        .about => L.settings.text(.sections_about),
    };
}

pub fn description(sec: Section) []const u8 {
    return switch (sec) {
        .general => L.settings.text(.sections_generalDesc),
        .appearance => L.settings.text(.sections_appearanceDesc),
        .files => L.settings.text(.sections_filesDesc),
        .shortcuts => L.settings.text(.sections_shortcutsDesc),
        .launcher => L.settings.text(.sections_launcherDesc),
        .disktree => L.settings.text(.sections_disktreeDesc),
        .git => L.settings.text(.sections_gitDesc),
        .about => L.settings.text(.sections_aboutDesc),
    };
}

/// The Settings page of window `w` (the tab at `settings://`).
pub fn view(svc: *Services, w: *Win, c: *ui.Context) void {
    const st = &svc.settings.view;
    var jumped = false;
    if (st.requested) |sec| {
        st.section = sec;
        st.query.clear();
        st.requested = null;
        jumped = true;
    }
    const th = c.theme;
    _ = c.open(.{ .width = .fill, .height = .fill, .background = th.background }, "settings-view");
    header(st, c);
    _ = c.open(.{ .direction = .row, .width = .fill, .grow = 1 }, null);
    nav(st, c);
    _ = c.leaf(.{ .width = .{ .px = 1 }, .height = .fill, .background = th.border }, .none, null);
    canvas(svc, w, c, jumped);
    c.end();
    c.end();
}

fn header(st: *state.State, c: *ui.Context) void {
    const th = c.theme;
    _ = c.open(.{ .direction = .row, .width = .fill, .height = .{ .px = 48 }, .padding = .xy(20, 0), .gap = 10, .align_items = .center }, null);
    icons.icon(c, "settings", .{ .size = 18, .tone = .muted });
    ui.text(c, L.common.text(.settings), .{ .size = theme.fontSize(c, 15), .weight = .semibold });
    _ = c.leaf(.{ .grow = 1 }, .none, null);
    // The "Find a setting" pill.
    _ = c.open(.{ .direction = .row, .width = .{ .px = 280 }, .height = .{ .px = 32 }, .padding = .xy(12, 0), .gap = 8, .align_items = .center, .radius = 16, .border = theme.tokens(c).input_border, .background = th.surface }, null);
    icons.icon(c, "search", .{ .size = 14, .tone = .muted });
    _ = c.open(.{ .grow = 1 }, "settings-search-input");
    _ = ui.textField(c, &st.query, .{ .width = .fill, .size = theme.fontSize(c, 13), .bare = true, .placeholder = L.settings.text(.findSetting), .label = L.settings.text(.findSetting) });
    c.end();
    if (st.query.text().len > 0) {
        if (common.iconButton(c, "x", .{ .size = 20, .icon_size = 12, .round = true, .tone = .muted, .label = L.settings.text(.clearSearch) }).clicked) st.query.clear();
    }
    c.end();
    c.end();
    _ = c.leaf(.{ .width = .fill, .height = .{ .px = 1 }, .background = th.border }, .none, null);
}

fn nav(st: *state.State, c: *ui.Context) void {
    const th = c.theme;
    const tk = theme.tokens(c);
    const searching = std.mem.trim(u8, st.query.text(), " \t").len > 0;
    _ = c.open(.{ .width = .{ .px = nav_width }, .height = .fill, .padding = .all(12), .gap = 2, .background = tk.sidebar_bg }, null);
    var key_buf: [32]u8 = undefined;
    inline for (comptime std.enums.values(Section)) |sec| {
        const key = std.fmt.bufPrint(&key_buf, "settings-nav-{s}", .{@tagName(sec)}) catch "";
        const on = !searching and st.section == sec;
        const box = c.open(.{ .direction = .row, .width = .fill, .height = .{ .px = 34 }, .padding = .xy(10, 0), .gap = 10, .align_items = .center, .radius = theme.metrics(c).radius, .background = if (on) tk.selection else null, .control = true }, key);
        const it = c.interact(box, .{ .focusable = true, .keys = true });
        if (!on and it.hovered) c.node(box).style.background = tk.hover;
        icons.icon(c, sec.icon(), .{ .size = 15, .tone = if (on) .primary else .muted });
        ui.text(c, title(sec), .{ .size = theme.fontSize(c, 13), .weight = if (on) .semibold else .regular, .color = if (on) th.text else th.muted });
        c.end();
        c.describe(it.id, .{ .role = .tab, .label = L.settings.t(c, .sectionA11y, .{ .label = title(sec) }), .selected = on });
        if (it.clicked) {
            st.section = sec;
            st.query.clear();
        }
    }
    c.end();
}

fn canvas(svc: *Services, w: *Win, c: *ui.Context, jumped: bool) void {
    const st = &svc.settings.view;
    if (jumped) c.scroll.put(c.gpa, c.peekId("settings-canvas"), 0) catch {};
    _ = c.open(.{ .grow = 1, .height = .fill, .scroll = true, .align_items = .center }, "settings-canvas");
    _ = c.open(.{ .width = .fill, .max_width = canvas_max, .padding = .xy(24, 32), .gap = 16 }, null);
    var x: w_.Ctx = .{ .svc = svc, .w = w, .st = st };
    const q = x.query();
    _ = c.open(.{ .width = .fill, .gap = 4, .padding = .{ .bottom = 8 } }, null);
    if (q.len > 0) {
        ui.text(c, L.settings.text(.searchResults), .{ .size = theme.fontSize(c, 20), .weight = .semibold });
        w_.note(c, L.settings.t(c, .showingMatching, .{ .query = q }));
    } else {
        ui.text(c, title(st.section), .{ .size = theme.fontSize(c, 20), .weight = .semibold });
        w_.note(c, description(st.section));
    }
    c.end();
    general.draw(&x, c);
    appearance.draw(&x, c);
    files.draw(&x, c);
    tools.shortcuts(&x, c);
    tools.launcher(&x, c);
    tools.diskTree(&x, c);
    git.draw(&x, c);
    about.draw(&x, c);
    if (x.shown == 0) empty(c);
    c.end();
    c.end();
}

fn empty(c: *ui.Context) void {
    _ = c.open(.{ .width = .fill, .padding = .xy(24, 48), .gap = 8, .align_items = .center }, "settings-empty");
    icons.icon(c, "search-x", .{ .size = 28, .tone = .muted });
    ui.text(c, L.settings.text(.noMatchingTitle), .{ .size = theme.fontSize(c, 14), .weight = .semibold });
    w_.note(c, L.settings.text(.noMatchingDesc));
    c.end();
}

test {
    _ = w_;
    _ = @import("settings_test.zig");
    _ = @import("../icons_more.zig");
}
