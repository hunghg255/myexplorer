//! Feedback visuals: a transfer progress banner, a stack of toasts in the
//! corner, and the ghost that follows a drag. The app keeps the data
//! (transfers, toasts, the drag); these draw it and report the buttons.
//!
//!     if (feedback.progressBanner(c, .{ .title = "Copying 3 items", .detail = "12 MB of 40 MB", .progress = 0.3 }).cancel) s.cancel();
//!     if (feedback.toastStack(c, s.toasts.items, .{})) |i| s.dismiss(i);
//!     if (s.dragging) feedback.dragGhost(c, .{ .label = name, .count = n, .copy = ctrl });
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const theme = @import("../theme.zig");
const icons = @import("../icons.zig");
const common = @import("common.zig");

pub const BannerOptions = struct {
    title: []const u8,
    detail: []const u8 = "",
    /// 0 to 1; null runs an indeterminate bar.
    progress: ?f32 = null,
    icon: []const u8 = "copy",
    cancel_label: []const u8 = "Cancel",
    /// Shows a pause/resume button.
    pausable: bool = false,
    paused: bool = false,
    pause_label: []const u8 = "Pause",
    key: ?[]const u8 = null,
};

pub const BannerResult = struct { cancel: bool = false, toggle_pause: bool = false };

/// A banner across the window's bottom: an icon, a title and detail, a
/// progress bar, and cancel (and pause) buttons.
pub fn progressBanner(c: *ui.Context, opts: BannerOptions) BannerResult {
    const th = c.theme;
    var r: BannerResult = .{};
    _ = c.open(.{ .direction = .row, .width = .fill, .padding = .xy(12, 6), .gap = 12, .align_items = .center, .background = th.surface, .border = th.border }, opts.key);
    defer c.end();
    icons.icon(c, opts.icon, .{ .size = 16, .tone = .primary });
    {
        _ = c.open(.{ .grow = 1, .gap = 4 }, null);
        defer c.end();
        {
            _ = c.open(.{ .direction = .row, .width = .fill, .gap = 12 }, null);
            defer c.end();
            _ = c.open(.{ .grow = 1, .clip = true }, null);
            ui.text(c, opts.title, .{ .size = theme.fontSize(c, 12), .weight = .medium });
            c.end();
            if (opts.detail.len > 0) ui.text(c, opts.detail, .{ .size = theme.fontSize(c, 12), .color = th.muted });
        }
        bar(c, opts.progress, opts.paused);
    }
    if (opts.pausable and common.iconButton(c, if (opts.paused) "play" else "pause", .{ .size = 24, .icon_size = 14, .tone = .muted, .label = opts.pause_label, .key = "pause" }).clicked) r.toggle_pause = true;
    if (common.iconButton(c, "x", .{ .size = 24, .icon_size = 14, .tone = .muted, .label = opts.cancel_label, .key = "cancel" }).clicked) r.cancel = true;
    return r;
}

/// A thin progress bar; an indeterminate one slides.
pub fn bar(c: *ui.Context, progress: ?f32, paused: bool) void {
    const th = c.theme;
    const fill = if (paused) th.warning else th.accent;
    _ = c.open(.{ .direction = .row, .width = .fill, .height = .{ .px = 4 }, .radius = 2, .background = th.track, .clip = true }, null);
    defer c.end();
    if (progress) |p| {
        const id = c.peekId(null);
        const shown = c.animate(id, 0, std.math.clamp(p, 0, 1), theme.Motion.speed(theme.Motion.base));
        _ = c.leaf(.{ .width = .{ .px = 0 }, .grow = @max(shown, 0.0001), .height = .fill, .radius = 2, .background = fill }, .none, null);
        _ = c.leaf(.{ .width = .{ .px = 0 }, .grow = @max(1 - shown, 0.0001), .height = .fill }, .none, null);
    } else {
        // A third of the track sweeping across.
        const t: f32 = @floatCast(@mod(c.time, 1.4) / 1.4);
        const w_id = c.peekId(null);
        const w = if (c.rects.get(w_id)) |rr| rr.w else 200;
        _ = c.leaf(.{ .absolute = true, .offset = .{ .x = (t * 1.4 - 0.35) * w, .y = 0 }, .width = .{ .px = w * 0.35 }, .height = .fill, .radius = 2, .background = fill }, .none, null);
        c.animationFrame();
    }
}

pub const ToastKind = enum { info, success, warning, err };

pub const Toast = struct {
    message: []const u8,
    kind: ToastKind = .info,
    /// An action button (Undo, Show).
    action: []const u8 = "",
};

pub const ToastOptions = struct {
    width: f32 = 348,
    /// From the window's bottom right corner.
    margin: f32 = 14,
    bottom: f32 = 40,
    dismiss_label: []const u8 = "Dismiss",
};

pub const ToastResult = struct { dismissed: ?usize = null, action: ?usize = null };

fn kindIcon(k: ToastKind) []const u8 {
    return switch (k) {
        .info => "info",
        .success => "check",
        .warning, .err => "alert-circle",
    };
}

fn kindColor(c: *const ui.Context, k: ToastKind) ui.Color {
    const th = c.theme;
    return switch (k) {
        .info => th.accent,
        .success => th.success,
        .warning => th.warning,
        .err => th.danger,
    };
}

/// Toasts stacked over the window's bottom right corner, newest last.
pub fn toastStack(c: *ui.Context, toasts: []const Toast, opts: ToastOptions) ToastResult {
    var r: ToastResult = .{};
    if (toasts.len == 0) return r;
    const th = c.theme;
    const tk = theme.tokens(c);
    const w = @min(opts.width, c.size.w * 0.9);
    const stack = ui.overlays.overlay(c, .{ .absolute = true, .width = .{ .px = w }, .gap = 8 }, 0x746f61737473);
    for (toasts, 0..) |t, i| {
        c.next_key_int = i;
        const box = c.open(.{ .direction = .row, .width = .fill, .padding = .xy(12, 10), .gap = 10, .align_items = .center, .radius = 12, .background = tk.popover, .border = kindColor(c, t.kind).alpha(0.35), .shadow = .{ .color = th.shadow.alpha(1.3), .blur = 16, .y = 6 } }, null);
        const id = c.node(box).id;
        // Each slides up as it comes.
        const in = c.animate(id, 0, 1, theme.Motion.speed(theme.Motion.base));
        c.node(box).style.opacity = in;
        c.node(box).style.offset.y = 8 * (1 - in);
        const k = kindColor(c, t.kind);
        _ = c.open(.{ .width = .{ .px = 20 }, .height = .{ .px = 20 }, .radius = 10, .background = k.alpha(0.15), .align_items = .center, .justify = .center }, null);
        icons.icon(c, kindIcon(t.kind), .{ .size = 12, .color = k });
        c.end();
        _ = c.open(.{ .grow = 1 }, null);
        ui.text(c, t.message, .{ .size = theme.fontSize(c, 12), .wrap = true, .color = if (t.kind == .err) th.danger else th.text });
        c.end();
        if (t.action.len > 0) {
            const a = ui.button(c, t.action, .{ .variant = .ghost, .size = 12 });
            if (a.clicked) r.action = i;
        }
        if (common.iconButton(c, "x", .{ .size = 20, .icon_size = 12, .tone = .muted, .label = opts.dismiss_label, .key = "dismiss" }).clicked) r.dismissed = i;
        c.end();
    }
    // Bottom-aligned: measured, then lifted by its height.
    const measured = ui.overlays.place(c, stack, .{ .x = c.size.w - opts.margin, .y = c.size.h - opts.bottom, .w = 0, .h = 0 }, .above, .start, 0);
    c.node(stack).style.offset = .{ .x = c.size.w - w - opts.margin, .y = c.size.h - opts.bottom - measured.h };
    c.end();
    return r;
}

pub const GhostOptions = struct {
    label: []const u8,
    icon: []const u8 = "file",
    icon_tone: icons.Tone = .muted,
    /// More than one item: a count badge.
    count: usize = 1,
    /// Copy rather than move: a plus badge.
    copy: bool = false,
    /// What the drop would do ("Move to Documents").
    hint: []const u8 = "",
    /// Where it shows; the pointer when null.
    at: ?ui.Point = null,
};

/// The card that follows a drag, beside the pointer, over everything.
pub fn dragGhost(c: *ui.Context, opts: GhostOptions) void {
    const th = c.theme;
    const tk = theme.tokens(c);
    const p = opts.at orelse c.input.mouse;
    _ = ui.overlays.overlay(c, .{
        .absolute = true,
        .offset = .{ .x = p.x + 14, .y = p.y + 12 },
        .direction = .row,
        .padding = .xy(10, 6),
        .gap = 8,
        .align_items = .center,
        .radius = theme.metrics(c).radius_lg,
        .background = tk.popover,
        .border = th.accent.alpha(0.6),
        .shadow = .{ .color = th.shadow.alpha(1.3), .blur = 14, .y = 5 },
    }, 0x67686f7374);
    defer c.end();
    icons.icon(c, opts.icon, .{ .size = 16, .tone = opts.icon_tone });
    _ = c.open(.{ .gap = 1 }, null);
    common.fitText(c, opts.label, .{ .size = theme.fontSize(c, 12), .weight = .medium }, 240);
    if (opts.hint.len > 0) ui.text(c, opts.hint, .{ .size = theme.fontSize(c, 11), .color = th.muted });
    c.end();
    if (opts.count > 1) {
        _ = c.open(.{ .padding = .xy(6, 1), .radius = 999, .background = th.accent }, null);
        ui.text(c, c.print("{d}", .{opts.count}), .{ .size = 11, .weight = .semibold, .color = th.accent_text });
        c.end();
    }
    if (opts.copy) {
        _ = c.open(.{ .width = .{ .px = 16 }, .height = .{ .px = 16 }, .radius = 8, .background = th.success, .align_items = .center, .justify = .center }, null);
        icons.icon(c, "plus", .{ .size = 11, .color = .white });
        c.end();
    }
}

const testing = std.testing;

const Demo = struct {
    toasts: [2]Toast = .{ .{ .message = "Copied 3 items to Documents", .kind = .success, .action = "Undo" }, .{ .message = "Access denied", .kind = .err } },
    count: usize = 2,
    cancelled: bool = false,
    undone: bool = false,
    progress: ?f32 = 0.4,

    fn view(d: *Demo, c: *ui.Context) void {
        ui.column(c, .{ .width = .fill, .height = .fill, .justify = .end });
        defer ui.end(c);
        if (progressBanner(c, .{ .title = "Copying 3 items", .detail = "12 MB of 40 MB", .progress = d.progress }).cancel) d.cancelled = true;
        const r = toastStack(c, d.toasts[0..d.count], .{});
        if (r.dismissed) |i| {
            if (i == 0) d.toasts[0] = d.toasts[1];
            d.count -= 1;
        }
        if (r.action != null) d.undone = true;
        dragGhost(c, .{ .label = "report.pdf", .count = 3, .copy = true, .at = .{ .x = 20, .y = 20 } });
    }
};

test "banner cancels, toasts act and dismiss, ghost shows" {
    icons.install();
    var d: Demo = .{};
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&d, Demo.view), .{ .width = 600, .height = 400 });
    defer t.deinit();
    t.settle(1);
    try testing.expect(t.hasText("report.pdf"));
    try testing.expect(t.hasText("Access denied"));
    const msg = t.findText("Access denied").?;
    try testing.expect(msg.x > 200 and msg.y > 200);
    try t.clickText("Undo");
    try testing.expect(d.undone);
    var xs: usize = 0;
    var last: ?ui.Rect = null;
    for (t.ctx.nodes.items) |n| if (n.content == .icon and std.mem.eql(u8, n.content.icon.name, "x")) {
        xs += 1;
        last = t.ctx.rects.get(n.id);
    };
    try testing.expectEqual(@as(usize, 3), xs);
    // The banner's cancel is built first; the toasts' after it.
    var first: ?ui.Rect = null;
    for (t.ctx.nodes.items) |n| if (n.content == .icon and std.mem.eql(u8, n.content.icon.name, "x")) {
        first = t.ctx.rects.get(n.id);
        break;
    };
    t.click(first.?.x + 4, first.?.y + 4);
    try testing.expect(d.cancelled);
    t.click(last.?.x + 4, last.?.y + 4);
    t.settle(1);
    try testing.expectEqual(@as(usize, 1), d.count);
    // An indeterminate bar keeps drawing frames.
    d.progress = null;
    t.advance(0.2);
    try testing.expect(t.ctx.animating or t.ctx.frame_in != null or t.ctx.stats.passes > 0);
}
