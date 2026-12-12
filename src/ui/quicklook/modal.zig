//! The Quick Look modal (VeloFiles' QuickLookModal, `quick-look-modal`):
//! a dialog with a header (icon, name, kind, size, lines or pages or
//! dimensions; previous/next, Wrap, Open, Open with, close) over the body
//! the preview's kind calls for. Space and Escape close it, Left and Right
//! step through the items, Page Up and Page Down turn PDF pages.
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const fs = @import("../../core/fs/fs.zig");
const preview = @import("../../core/preview/preview.zig");
const app = @import("../../app/app.zig");
const theme = @import("../theme.zig");
const icons = @import("../icons.zig");
const common = @import("../widgets/common.zig");
const L = @import("../../i18n/i18n.zig").L;
const State = @import("state.zig").State;
const bodies = @import("bodies.zig");
const media = @import("media.zig");
const model_view = @import("model_view.zig");

const S = ui.Shortcut;

/// What the app does for the modal, besides reading its `Result`: each is
/// optional and called in the frame it is asked for.
pub const Hooks = struct {
    ctx: ?*anyopaque = null,
    open_external: ?*const fn (ctx: ?*anyopaque, entry: fs.FileEntry) void = null,
    open_with: ?*const fn (ctx: ?*anyopaque, entry: fs.FileEntry) void = null,
    /// An archive entry needs the archive's password (`invalid`: the one
    /// given was wrong).
    unlock_archive: ?*const fn (ctx: ?*anyopaque, archive_path: []const u8, invalid: bool) void = null,
};

pub const Context = struct {
    entry: fs.FileEntry,
    hooks: Hooks = .{},
    /// Shows the previous/next buttons (more than one item to step through).
    can_step: bool = true,
    /// The local time zone's offset, for the modified date.
    tz_min: i32 = 0,
};

pub const Result = struct {
    /// Escape, Space, the close button or a press outside: close Quick Look.
    close: bool = false,
    /// -1 / +1: show the previous / next item (Left, Right, the buttons).
    step: i2 = 0,
    /// Open the entry in its app (Open, "Open externally"); close too.
    open_external: bool = false,
    /// Show the system's Open with dialog for the entry.
    open_with: bool = false,
    /// Ask for the archive's password, then preview again.
    unlock_archive: bool = false,
};

pub fn view(c: *ui.Context, s: *State, ctx: Context) Result {
    var r: Result = .{};
    s.sync(ctx.entry);
    // The key that opened it (Space) is not one that closes it.
    if (s.dialog.open) keys(c, s, &r) else s.dialog.show();
    const w = @min(860, c.size.w * 0.92);
    const h = @min(620, c.size.h * 0.88);
    const d = ui.dialog(c, &s.dialog, .{ .width = .{ .px = w }, .padding = .{}, .gap = 0 }) orelse {
        r.close = true;
        return r;
    };
    const panel = d.panelStyle();
    panel.clip = true;
    panel.background = theme.tokens(c).popover;
    const root = c.open(.{ .width = .fill, .height = .{ .px = h } }, "quick-look-modal");
    c.describe(c.node(root).id, .{ .role = .group, .label = ctx.entry.name });
    header(c, s, ctx, &r);
    _ = c.open(.{ .width = .fill, .height = .fill, .grow = 1, .clip = true }, "quick-look-body");
    body(c, s, ctx, &r);
    c.end();
    c.end();
    d.end();
    if (r.close or r.open_external) s.dialog.dismiss(c);
    if (r.open_external) if (ctx.hooks.open_external) |f| f(ctx.hooks.ctx, ctx.entry);
    if (r.open_with) if (ctx.hooks.open_with) |f| f(ctx.hooks.ctx, ctx.entry);
    if (r.unlock_archive) if (ctx.hooks.unlock_archive) |f| {
        const split = preview.splitArchivePath(ctx.entry.path);
        f(ctx.hooks.ctx, if (split) |sp| sp.archive else ctx.entry.path, bodies.passwordInvalid(s));
    };
    return r;
}

fn keys(c: *ui.Context, s: *State, r: *Result) void {
    const editing = if (s.editor) |*e| c.focus == e.area.id and c.focus != 0 else false;
    if (c.shortcut(.{ .key = ' ' }) or std.mem.eql(u8, c.input.chars, " ")) {
        c.input.chars = "";
        r.close = true;
    }
    if (c.input.key == .escape) {
        c.input.key = null;
        r.close = true;
    }
    if (!editing) {
        if (c.shortcut(.{ .key = S.left })) r.step = -1;
        if (c.shortcut(.{ .key = S.right })) r.step = 1;
    }
    if (s.pdfPage()) |pg| {
        if (c.shortcut(.{ .key = S.page_down }) and s.page + 1 < pg.page_count) s.goToPage(s.page + 1);
        if (c.shortcut(.{ .key = S.page_up }) and s.page > 0) s.goToPage(s.page - 1);
    }
}

pub fn kindText(c: *ui.Context, e: fs.FileEntry) []const u8 {
    if (e.is_dir) return L.kind.text(.folder);
    if (e.extension.len > 0) {
        var up: [32]u8 = undefined;
        const n = @min(e.extension.len, up.len);
        return L.kind.t(c, .extFile, .{ .ext = std.ascii.upperString(up[0..n], e.extension[0..n]) });
    }
    return switch (e.kind) {
        .folder => L.kind.text(.folder),
        .image => L.kind.text(.image),
        .code => L.kind.text(.code),
        .document => L.kind.text(.document),
        .archive => L.kind.text(.archive),
        .audio => L.kind.text(.audio),
        .video => L.kind.text(.video),
        .executable => L.kind.text(.executable),
        .file => L.kind.text(.file),
    };
}

fn header(c: *ui.Context, s: *State, ctx: Context, r: *Result) void {
    const th = c.theme;
    const e = ctx.entry;
    const sz = theme.fontSize(c, 12);
    _ = c.open(.{ .direction = .row, .width = .fill, .height = .{ .px = 48 }, .align_items = .center, .gap = 12, .padding = .xy(16, 0), .background = th.surface }, "quick-look-header");
    _ = c.open(.{ .direction = .row, .grow = 1, .width = .fill, .align_items = .center, .gap = 8, .clip = true }, null);
    const fi = icons.forFile(e.name, e.is_dir, icons.kindOf(e.kind));
    icons.icon(c, fi.name, .{ .size = 18, .tone = fi.tone });
    const room = @max(80, c.size.w * 0.92 - 520);
    common.fitText(c, e.name, .{ .size = theme.fontSize(c, 14), .weight = .semibold }, room);
    ui.badge(c, kindText(c, e), th.muted);
    var buf: [32]u8 = undefined;
    if (!e.is_dir) ui.text(c, app.format.bytes(&buf, e.size), .{ .size = sz, .color = th.muted });
    if (s.ready()) |p| facts(c, s, p);
    c.end();
    _ = c.open(.{ .direction = .row, .align_items = .center, .gap = 4 }, null);
    if (ctx.can_step) {
        if (common.iconButton(c, "arrow-left", .{ .label = L.quickLook.text(.prevItem), .shortcut = "Left", .key = "ql-prev" }).clicked) r.step = -1;
        if (common.iconButton(c, "arrow-right", .{ .label = L.quickLook.text(.nextItem), .shortcut = "Right", .key = "ql-next" }).clicked) r.step = 1;
    }
    if (s.ready()) |p| if ((p.mode == .code or p.mode == .text) and s.editor != null) {
        if (toggleButton(c, L.quickLook.text(.wrap), s.wrap)) s.wrap = !s.wrap;
    };
    if (ui.button(c, L.common.text(.open), .{ .size = sz, .icon = if (e.is_dir) "folder" else "external-link" }).clicked) r.open_external = true;
    if (!e.is_dir and ui.button(c, L.common.text(.openWith), .{ .size = sz, .variant = .ghost }).clicked) r.open_with = true;
    if (common.iconButton(c, "x", .{ .label = L.quickLook.text(.closeQuickLook), .shortcut = "Esc", .key = "ql-close" }).clicked) r.close = true;
    c.end();
    c.end();
    _ = c.leaf(.{ .width = .fill, .height = .{ .px = 1 }, .background = th.border }, .none, null);
}

/// Lines, pages, items or pixels, after the size.
fn facts(c: *ui.Context, s: *State, p: *const preview.Preview) void {
    const st: ui.TextStyle = .{ .size = theme.fontSize(c, 12), .color = c.theme.muted };
    switch (p.mode) {
        .directory => ui.text(c, if (p.child_count == 1) L.statusBar.text(.countSingle) else L.statusBar.t(c, .countMany, .{ .count = c.print("{d}", .{p.child_count}) }), st),
        .pdf => if (s.pdfPage()) |pg| if (pg.page_count == 1) ui.text(c, L.quickLook.text(.onePage), st),
        .table => {},
        .image => if (p.image) |im| ui.text(c, c.print("{d} × {d} px", .{ im.source_width, im.source_height }), st),
        else => if (p.line_count > 0) ui.text(c, L.quickLook.t(c, .lines, .{ .count = c.print("{d}", .{p.line_count}) }), st),
    }
}

/// A small outlined button shown pressed in while `on`.
pub fn toggleButton(c: *ui.Context, label: []const u8, on: bool) bool {
    const th = c.theme;
    const tk = theme.tokens(c);
    const box = c.open(.{ .direction = .row, .padding = .xy(8, 3), .radius = theme.metrics(c).radius, .border = tk.input_border, .background = if (on) th.surface_hover else null, .control = true, .align_items = .center }, label);
    const it = c.interact(box, .{ .focusable = true, .keys = true });
    if (it.hovered and !on) c.node(box).style.background = tk.hover;
    ui.text(c, label, .{ .size = theme.fontSize(c, 12), .weight = if (on) .semibold else .regular, .color = if (on) th.text else th.muted });
    c.end();
    c.describe(it.id, .{ .role = .button, .label = label, .checked = if (on) .on else .off });
    return it.clicked;
}

fn body(c: *ui.Context, s: *State, ctx: Context, r: *Result) void {
    if (s.failure) |err| return bodies.failed(c, err);
    const p = s.ready() orelse return bodies.loading(c, L.quickLook.text(.loading));
    if (bodies.passwordNote(p.note)) |invalid| {
        if (bodies.password(c, ctx.entry, invalid)) r.unlock_archive = true;
        return;
    }
    switch (p.mode) {
        .image => media.image(c, s, p),
        .pdf => media.pdf(c, s),
        .video, .audio => if (media.av(c, s, ctx.entry, kindText(c, ctx.entry), p)) {
            r.open_external = true;
        },
        .model3d => model_view.view(c, s, p),
        .table => bodies.table(c, p),
        .markdown => bodies.markdown(c, s, p),
        .code, .text => bodies.code(c, s, p, ctx.entry),
        .binary, .directory => bodies.summary(c, ctx.entry, kindText(c, ctx.entry), p, ctx.tz_min),
    }
}
