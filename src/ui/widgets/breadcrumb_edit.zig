//! The breadcrumb's edit mode: a text field in the pill, all its text
//! selected as it opens, and below it a popup of suggestions the caller
//! supplies (folders and drives). Up and Down move among them, Tab asks to
//! complete, Enter commits, Escape or a click away cancels.
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const theme = @import("../theme.zig");
const icons = @import("../icons.zig");
const common = @import("common.zig");
const crumbs = @import("breadcrumb.zig");

pub const Suggestion = struct {
    label: []const u8,
    /// What Enter commits when it is highlighted.
    path: []const u8,
    icon: []const u8 = "folder",
    /// Shown muted after the label (a drive's free space).
    detail: []const u8 = "",
};

pub const max_rows = 10;
pub const row_h: f32 = 28;

pub fn field(c: *ui.Context, s: *crumbs.State, opts: crumbs.Options, pill: ui.Interaction, r: *crumbs.Result) void {
    s.edit_frames +|= 1;
    icons.icon(c, "folder-open", .{ .size = 14, .tone = .muted, .frame = 26 });
    const id = c.peekId(null);
    if (s.focus_pending) {
        c.focus = id;
        s.focus_pending = false;
    }
    const n_sugg = @min(opts.suggestions.len, max_rows);
    // Keys before the field: it would take Up, Down and Escape as edits.
    if (c.focus == id) if (c.input.key) |k| switch (k) {
        .down => {
            c.input.key = null;
            if (n_sugg > 0) s.highlight = if (s.highlight) |h| @min(h + 1, n_sugg - 1) else 0;
            c.changed = true;
        },
        .up => {
            c.input.key = null;
            if (s.highlight) |h| s.highlight = if (h == 0) null else h - 1;
            c.changed = true;
        },
        .escape => {
            c.input.key = null;
            s.stopEdit();
            r.cancelled = true;
            c.changed = true;
            return;
        },
        .tab => {
            c.input.key = null;
            r.complete = true;
            if (s.highlight) |h| if (h < n_sugg) s.buffer.set(opts.suggestions[h].path);
            r.text_changed = true;
            c.changed = true;
        },
        else => {},
    };
    const fr = ui.textField(c, &s.buffer, .{ .bare = true, .width = .fill, .size = theme.fontSize(c, 13), .placeholder = opts.placeholder });
    if (fr.changed) {
        r.text_changed = true;
        s.highlight = null;
    }
    if (fr.submitted) {
        r.commit = if (s.highlight) |h| (if (h < n_sugg) opts.suggestions[h].path else s.text()) else s.text();
        s.stopEdit();
        c.changed = true;
        return;
    }
    // A click away ends editing.
    if (s.popup_id != 0 and ui.overlays.hotIn(c, s.popup_id)) {
        // A press on the suggestions keeps the field's focus.
        c.focus = id;
    } else if (s.edit_frames > 2 and c.focus != id) {
        s.stopEdit();
        r.cancelled = true;
        c.changed = true;
        return;
    }
    if (n_sugg > 0) popup(c, s, opts, pill, r) else {
        s.popup_id = 0;
    }
}

fn popup(c: *ui.Context, s: *crumbs.State, opts: crumbs.Options, pill: ui.Interaction, r: *crumbs.Result) void {
    const th = c.theme;
    const tk = theme.tokens(c);
    const anchor = pill.rect orelse return;
    const w = std.math.clamp(anchor.w, 320, 680);
    const box = ui.overlays.overlay(c, .{
        .absolute = true,
        .width = .{ .px = w },
        .padding = .all(4),
        .gap = 0,
        .radius = theme.metrics(c).radius_lg,
        .background = tk.popover,
        .border = th.border,
        .shadow = .{ .color = th.shadow.alpha(1.2), .blur = 16, .y = 6 },
    }, @intFromPtr(s));
    s.popup_id = c.interact(box, .{}).id;
    if (opts.suggestions_header.len > 0) {
        _ = c.open(.{ .padding = .xy(8, 4) }, null);
        ui.text(c, opts.suggestions_header, .{ .size = theme.fontSize(c, 11), .weight = .semibold, .color = th.muted });
        c.end();
    }
    for (opts.suggestions[0..@min(opts.suggestions.len, max_rows)], 0..) |sg, i| {
        c.next_key_int = i;
        const row = c.open(.{ .direction = .row, .width = .fill, .height = .{ .px = row_h }, .padding = .xy(8, 0), .gap = 8, .align_items = .center, .radius = theme.metrics(c).radius }, null);
        const it = c.interact(row, .{});
        const lit = s.highlight == i;
        const hover = c.animate(it.id, 0, if (it.hovered) 1 else 0, theme.Motion.speed(theme.Motion.instant));
        if (lit) c.node(row).style.background = tk.selection else if (hover > 0.01) c.node(row).style.background = tk.hover.alpha(hover * tk.hover.a);
        icons.icon(c, sg.icon, .{ .size = 14, .tone = if (std.mem.eql(u8, sg.icon, "hard-drive")) .primary else .folder });
        common.fitText(c, sg.label, .{ .size = theme.fontSize(c, 13) }, w - 120);
        ui.spacer(c);
        if (sg.detail.len > 0) ui.text(c, sg.detail, .{ .size = theme.fontSize(c, 11), .color = th.muted });
        c.end();
        if (it.clicked) {
            r.commit = sg.path;
            s.stopEdit();
            c.changed = true;
        }
    }
    if (opts.suggestions_hint.len > 0) {
        _ = c.open(.{ .width = .fill, .padding = .{ .left = 8, .right = 8, .top = 6, .bottom = 4 } }, null);
        ui.text(c, opts.suggestions_hint, .{ .size = theme.fontSize(c, 11), .color = th.muted });
        c.end();
    }
    _ = ui.overlays.place(c, box, anchor, .below, .start, 4);
    c.end();
}

const testing = std.testing;

const Demo = struct {
    s: crumbs.State = .{},
    segments: []const crumbs.Segment = &.{
        .{ .label = "C:", .icon = "hard-drive" },
        .{ .label = "Users" },
        .{ .label = "alice" },
        .{ .label = "Documents" },
        .{ .label = "Projects" },
        .{ .label = "myexplorer" },
    },
    suggestions: []const Suggestion = &.{
        .{ .label = "Documents", .path = "C:\\Users\\alice\\Documents" },
        .{ .label = "Downloads", .path = "C:\\Users\\alice\\Downloads" },
    },
    width: f32 = 600,
    last: crumbs.Result = .{},
    navigated: ?usize = null,
    committed: [128]u8 = undefined,
    committed_len: usize = 0,
    cancelled: bool = false,

    fn view(d: *Demo, c: *ui.Context) void {
        ui.column(c, .{ .padding = .all(8), .width = .fill });
        defer ui.end(c);
        const r = crumbs.breadcrumb(c, &d.s, d.segments, .{
            .width = .{ .px = d.width },
            .edit_text = "C:\\Users\\alice\\Documents\\Projects\\myexplorer",
            .suggestions = if (d.s.editing) d.suggestions else &.{},
            .suggestions_header = "Folders and drives",
            .menu_items = &.{ .{ .label = "src" }, .{ .label = "docs" } },
        });
        d.last = r;
        if (r.navigate) |i| d.navigated = i;
        if (r.cancelled) d.cancelled = true;
        if (r.commit) |t| {
            @memcpy(d.committed[0..t.len], t);
            d.committed_len = t.len;
        }
    }
};

test "segments navigate; narrow widths hide ancestors in a menu" {
    icons.install();
    var d: Demo = .{};
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&d, Demo.view), .{ .width = 700, .height = 300 });
    defer t.deinit();
    try testing.expect(t.hasText("Users"));
    try t.clickText("Documents");
    try testing.expectEqual(@as(?usize, 3), d.navigated);
    d.width = 260;
    t.frame();
    t.frame();
    try testing.expect(t.hasText("myexplorer"));
    try testing.expect(!t.hasText("Users"));
}

test "a click on the empty part edits; suggestions and Enter commit" {
    icons.install();
    var d: Demo = .{};
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&d, Demo.view), .{ .width = 700, .height = 300 });
    defer t.deinit();
    t.click(560, 24);
    t.frame();
    try testing.expect(d.s.editing);
    try testing.expect(t.hasText("Folders and drives"));
    t.key(.down);
    t.key(.down);
    try testing.expectEqual(@as(?usize, 1), d.s.highlight);
    t.key(.enter);
    t.frame();
    try testing.expectEqualStrings("C:\\Users\\alice\\Downloads", d.committed[0..d.committed_len]);
    try testing.expect(!d.s.editing);
    // Escape cancels.
    d.s.startEdit("C:\\");
    t.frame();
    t.frame();
    t.key(.escape);
    try testing.expect(d.cancelled and !d.s.editing);
}

test "typing replaces the selected path" {
    icons.install();
    var d: Demo = .{};
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&d, Demo.view), .{ .width = 700, .height = 300 });
    defer t.deinit();
    d.s.startEdit("C:\\Users");
    t.frame();
    t.frame();
    t.typeText("D:\\");
    try testing.expectEqualStrings("D:\\", d.s.text());
    try testing.expect(d.last.text_changed or d.s.text().len == 3);
    try t.clickText("Documents");
    try testing.expectEqualStrings("C:\\Users\\alice\\Documents", d.committed[0..d.committed_len]);
}
