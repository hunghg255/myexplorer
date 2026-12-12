//! Tab and pane-header drags (VeloFiles `dragDrop.ts`, tab and pane
//! parts). A tab dropped on another tab joins it as its right pane, once
//! the pointer has rested on it (`tab_split_dwell_ms`) or with Shift; a
//! tab dropped on a half of the workspace joins the shown tab on that
//! side; far below the strip it opens in a new window. A dual pane's
//! header dropped on the tab bar detaches that pane to a new tab, and
//! dropped on the other half swaps the panes.
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const app = @import("../../app/app.zig");
const glue = @import("../../glue/glue.zig");
const theme = @import("../theme.zig");
const feedback = @import("../widgets/feedback.zig");
const tab_strip = @import("../widgets/tab_strip.zig");
const L = @import("../../i18n/i18n.zig").L;
const Win = glue.Win;
const PaneId = app.pane.PaneId;
const dd = app.drag_drop;

pub const TabTarget = union(enum) {
    none,
    /// Join this tab (by id) as its right pane.
    split: u32,
    /// Join the shown tab on this side.
    workspace: PaneId,
    detach,
};

pub const PaneTarget = enum { none, tab_bar, swap };

pub const PaneDrag = struct {
    source: PaneId,
    start: ui.Point,
    active: bool = false,
};

pub const State = struct {
    /// The tab the pointer rests on, since when it rested (seconds), and
    /// the tab whose dwell completed.
    dwell_key: ?u64 = null,
    dwell_anchor: ui.Point = .{},
    dwell_s: f32 = 0,
    armed_key: ?u64 = null,
    tab_target: TabTarget = .none,
    pane_drag: ?PaneDrag = null,
    pane_target: PaneTarget = .none,
    /// The files area (both panes), last frame, in window points.
    workspace: ?ui.Rect = null,
    /// The tab bar's bottom edge.
    bar_bottom: f32 = 40,

    pub fn resetTab(s: *State) void {
        s.dwell_key = null;
        s.dwell_s = 0;
        s.armed_key = null;
        s.tab_target = .none;
    }
};

/// Whether the pointer at `x` inside a tab `w` wide is off its edges
/// (which reorder): VeloFiles keeps min(14, 15%) each side, none with Shift.
pub fn inSplitZone(x: f32, w: f32, shift: bool) bool {
    const margin: f32 = if (shift) 0 else @min(14, w * 0.15);
    return x >= margin and x <= w - margin;
}

/// Advances the dwell on tab `key` (null: over none) by `dt`; true once
/// the pointer rested `tab_split_dwell_ms` within the tolerance.
pub fn dwell(s: *State, key: ?u64, pos: ui.Point, dt: f32) bool {
    const k = key orelse {
        s.dwell_key = null;
        s.armed_key = null;
        return false;
    };
    if (s.armed_key == k) return true;
    const tol: f32 = dd.tab_split_dwell_tolerance;
    const moved = @abs(pos.x - s.dwell_anchor.x) > tol or @abs(pos.y - s.dwell_anchor.y) > tol;
    if (s.dwell_key != k or moved) {
        s.dwell_key = k;
        s.dwell_anchor = pos;
        s.dwell_s = 0;
        s.armed_key = null;
        return false;
    }
    s.dwell_s += dt;
    if (s.dwell_s * 1000 >= dd.tab_split_dwell_ms) {
        s.armed_key = k;
        return true;
    }
    return false;
}

/// The half of `ws` under `p`.
pub fn sideOf(ws: ui.Rect, p: ui.Point) ?PaneId {
    if (p.x < ws.x or p.x > ws.x + ws.w or p.y < ws.y or p.y > ws.y + ws.h) return null;
    return if (p.x < ws.x + ws.w / 2) .left else .right;
}

/// Where a pane header dragged from `source` would drop.
pub fn paneTarget(p: ui.Point, bar_bottom: f32, ws: ?ui.Rect, source: PaneId) PaneTarget {
    if (p.y <= @max(bar_bottom + 24, 60)) return .tab_bar;
    const r = ws orelse return .none;
    const side = sideOf(r, p) orelse return .none;
    return if (side != source) .swap else .none;
}

/// The split target's index in the strip, for `tab_strip.Options`.
pub fn splitIndex(w: *Win) ?usize {
    const id = switch (w.view.tab_drag.tab_target) {
        .split => |x| x,
        else => return null,
    };
    return w.tabs.tabIndex(id);
}

/// Follows a tab drag the strip reported: picks the target, and drops on
/// release. True when the drop was handled here (the strip's reorder and
/// the detach must not apply).
pub fn followTab(w: *Win, c: *ui.Context, report: ?tab_strip.DragReport) bool {
    const s = &w.view.tab_drag;
    const d = report orelse {
        s.resetTab();
        return false;
    };
    const ts = &w.tabs;
    if (d.index >= ts.tabs.items.len) return false;
    const src = &ts.tabs.items[d.index];
    const can_merge = app.tabs.canMergeIntoDualPane(src);
    s.tab_target = .none;
    // On another tab: split after the dwell, or at once with Shift.
    var over_key: ?u64 = null;
    if (!d.outside) if (d.over) |o| {
        const dst = &ts.tabs.items[o];
        if (can_merge and app.tabs.canAcceptSplit(dst) and inSplitZone(d.over_x, d.over_w, c.input.shift)) {
            over_key = dst.id;
            if (c.input.shift or dwell(s, dst.id, d.pos, c.dt)) s.tab_target = .{ .split = dst.id };
        }
    };
    if (over_key == null) _ = dwell(s, null, d.pos, c.dt) else if (s.tab_target == .none) c.animationFrame();
    // Off the strip: a workspace half joins the shown tab, else detach.
    if (d.outside) {
        const shown = ts.activeTab();
        if (s.workspace) |ws| if (sideOf(ws, d.pos)) |side| {
            if (shown.id != src.id and can_merge and app.tabs.canAcceptSplit(shown)) s.tab_target = .{ .workspace = side };
        };
        if (s.tab_target == .none and ts.tabs.items.len > 1 and d.pos.y > s.bar_bottom + 24) s.tab_target = .detach;
    }
    if (!d.released) return s.tab_target != .none and s.tab_target != .detach;
    const target = s.tab_target;
    s.resetTab();
    switch (target) {
        .none => return false,
        .split => |dst| _ = ts.mergeTabIntoDualPane(src.id, dst, .right) catch {},
        .workspace => |side| _ = ts.mergeTabIntoDualPane(src.id, ts.active_tab_id, side) catch {},
        .detach => return false,
    }
    w.ex.redraw();
    return true;
}

/// Starts a pane-header drag (a press on the header of `source`).
pub fn pressHeader(w: *Win, c: *ui.Context, source: PaneId) void {
    w.view.tab_drag.pane_drag = .{ .source = source, .start = c.input.mouse };
}

/// Follows a pane-header drag; drops on release.
pub fn followPane(w: *Win, c: *ui.Context) void {
    const s = &w.view.tab_drag;
    const d = &(s.pane_drag orelse return);
    const p = c.input.mouse;
    if (!c.input.down) {
        // Read before clearing: `d` points into `s.pane_drag`.
        const target = if (d.active) s.pane_target else .none;
        const source = d.source;
        s.pane_drag = null;
        s.pane_target = .none;
        if (!w.tabs.activeTab().dual_pane) return;
        switch (target) {
            .none => {},
            .tab_bar => _ = w.tabs.splitPaneToNewTab(source, null) catch {},
            .swap => w.tabs.swapDualPanes(),
        }
        w.ex.redraw();
        return;
    }
    if (!d.active) {
        const th: f32 = 8;
        if (@abs(p.x - d.start.x) < th and @abs(p.y - d.start.y) < th) return;
        d.active = true;
    }
    c.wants_moves = true;
    s.pane_target = paneTarget(p, s.bar_bottom, s.workspace, d.source);
}

/// What a drag would do, drawn over the window: the workspace half that
/// a tab joins, and a card by the pointer.
pub fn overlay(w: *Win, c: *ui.Context) void {
    const s = &w.view.tab_drag;
    const tk = theme.tokens(c);
    if (s.tab_target == .workspace) if (s.workspace) |ws| {
        const half = ws.w / 2;
        const x = if (s.tab_target.workspace == .left) ws.x else ws.x + half;
        _ = c.leaf(.{ .absolute = true, .offset = .{ .x = x + 4, .y = ws.y + 4 }, .width = .{ .px = half - 8 }, .height = .{ .px = ws.h - 8 }, .radius = theme.metrics(c).radius_lg, .background = tk.drop_fill, .border = tk.drop_border, .border_width = 2 }, .none, "tab-drop-half");
    };
    const Ghost = struct { []const u8, []const u8 };
    const label: []const u8, const icon: []const u8 = @as(Ghost, switch (s.tab_target) {
        .split => |id| .{ L.dragGhost.t(c, .splitWith, .{ .label = tabLabel(w, c, id) }), "columns-2" },
        .workspace => |side| .{ if (side == .left) L.dragGhost.text(.splitLeft) else L.dragGhost.text(.splitRight), "columns-2" },
        .detach => .{ L.dragGhost.text(.detachToNewWindow), "external-link" },
        .none => switch (s.pane_target) {
            .tab_bar => .{ L.dragGhost.text(.detachToNewTab), "external-link" },
            .swap => .{ L.dragGhost.text(.swapPanes), "arrow-left-right" },
            .none => return,
        },
    });
    feedback.dragGhost(c, .{ .label = label, .icon = icon, .icon_tone = .primary });
}

fn tabLabel(w: *Win, c: *ui.Context, id: u32) []const u8 {
    const titles = w.tabs.title(id);
    return @import("labels.zig").title(c, titles[0]);
}

const testing = std.testing;

test "the split zone leaves the edges to reordering" {
    try testing.expect(!inSplitZone(5, 120, false));
    try testing.expect(inSplitZone(60, 120, false));
    try testing.expect(!inSplitZone(115, 120, false));
    try testing.expect(inSplitZone(1, 120, true));
}

test "a dwell arms after the delay, and moving restarts it" {
    var s: State = .{};
    try testing.expect(!dwell(&s, 7, .{ .x = 10, .y = 10 }, 0));
    try testing.expect(!dwell(&s, 7, .{ .x = 12, .y = 10 }, 0.2));
    try testing.expect(dwell(&s, 7, .{ .x = 13, .y = 11 }, 0.25));
    try testing.expect(dwell(&s, 7, .{ .x = 40, .y = 11 }, 0));
    // Another tab starts over; leaving every tab disarms.
    try testing.expect(!dwell(&s, 8, .{ .x = 200, .y = 10 }, 0.5));
    _ = dwell(&s, null, .{}, 0);
    try testing.expect(s.armed_key == null);
    try testing.expect(!dwell(&s, 8, .{ .x = 200, .y = 10 }, 0));
    try testing.expect(!dwell(&s, 8, .{ .x = 230, .y = 10 }, 0.5));
}

test "workspace halves and pane targets" {
    const ws: ui.Rect = .{ .x = 200, .y = 100, .w = 800, .h = 600 };
    try testing.expectEqual(@as(?PaneId, .left), sideOf(ws, .{ .x = 300, .y = 300 }));
    try testing.expectEqual(@as(?PaneId, .right), sideOf(ws, .{ .x = 700, .y = 300 }));
    try testing.expectEqual(@as(?PaneId, null), sideOf(ws, .{ .x = 100, .y = 300 }));
    try testing.expectEqual(PaneTarget.tab_bar, paneTarget(.{ .x = 500, .y = 30 }, 40, ws, .left));
    try testing.expectEqual(PaneTarget.swap, paneTarget(.{ .x = 800, .y = 300 }, 40, ws, .left));
    try testing.expectEqual(PaneTarget.none, paneTarget(.{ .x = 300, .y = 300 }, 40, ws, .left));
}
