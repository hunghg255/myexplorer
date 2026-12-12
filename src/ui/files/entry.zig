//! What the details and grid views share: an entry's icon, name (or the
//! inline rename field), tag dots, size and kind texts, and the list's
//! group headers.
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const app = @import("../../app/app.zig");
const glue = @import("../../glue/glue.zig");
const fs = @import("../../core/fs/fs.zig");
const theme = @import("../theme.zig");
const icons = @import("../icons.zig");
const vlist = @import("../widgets/virtual_list.zig");
const L = @import("../../i18n/i18n.zig").L;
const Win = glue.Win;
const PaneId = app.pane.PaneId;

pub fn kindLabels() app.format.KindLabels {
    return .{
        .folder = L.kind.text(.folder),
        .image = L.kind.text(.image),
        .code = L.kind.text(.code),
        .document = L.kind.text(.document),
        .archive = L.kind.text(.archive),
        .audio = L.kind.text(.audio),
        .video = L.kind.text(.video),
        .executable = L.kind.text(.executable),
        .file = L.kind.text(.file),
    };
}

pub fn kindText(c: *ui.Context, e: fs.FileEntry) []const u8 {
    if (!e.is_dir and e.extension.len > 0) {
        var up: [32]u8 = undefined;
        const n = @min(e.extension.len, up.len);
        return L.kind.t(c, .extFile, .{ .ext = std.ascii.upperString(up[0..n], e.extension[0..n]) });
    }
    var buf: [64]u8 = undefined;
    return c.alloc().dupe(u8, kindLabels().label(&buf, e)) catch "";
}

/// The entry's git badge, when its pane is in a repository.
pub fn gitStatus(w: *Win, e: fs.FileEntry) ?icons.GitStatus {
    const k = w.ex.git.badgeFor(&w.ex.prefs, e.path) orelse return null;
    return switch (k) {
        .none => null,
        inline else => |x| @field(icons.GitStatus, @tagName(x)),
    };
}

/// Size text: files their bytes; folders their computed size, "…" while
/// computing, "—" when unknown.
pub fn sizeText(w: *Win, c: *ui.Context, e: fs.FileEntry) []const u8 {
    var buf: [32]u8 = undefined;
    if (!e.is_dir) return c.alloc().dupe(u8, app.format.bytes(&buf, e.size)) catch "";
    if (w.ex.sizes.sizeFor(e.path, e.modified_ms)) |s| return c.alloc().dupe(u8, app.format.bytes(&buf, s.bytes)) catch "";
    if (w.ex.sizes.isCalculating(e.path)) return "…";
    return "—";
}

pub fn dateText(w: *Win, c: *ui.Context, e: fs.FileEntry) []const u8 {
    var buf: [32]u8 = undefined;
    return c.alloc().dupe(u8, app.format.date(&buf, e.modified_ms, w.ex.tz_min)) catch "";
}

pub fn tagColors(w: *Win, c: *ui.Context, path: []const u8) []const theme.TagColor {
    if (!w.ex.prefs.file_tags_enabled) return &.{};
    const tags = w.ex.tags.forPath(path);
    if (tags.len == 0) return &.{};
    const out = c.alloc().alloc(theme.TagColor, tags.len) catch return &.{};
    for (tags, out) |t, *o| o.* = @fromBackingInt(@as(u3, @intCast(@backingInt(t))));
    return out;
}

pub fn icon(e: fs.FileEntry) icons.FileIcon {
    return icons.forFile(e.name, e.is_dir, icons.kindOf(e.kind));
}

/// Cut entries and those being dragged show faded.
pub fn faded(w: *Win, e: fs.FileEntry) bool {
    if (w.ex.clipboard.mode == .cut and w.ex.clipboard.isCut(e.path)) return true;
    if (w.view.drag.active) for (w.view.drag.paths.items) |p| if (std.mem.eql(u8, p, e.path)) return true;
    return false;
}

/// The inline rename field in place of a name: Enter commits, Escape
/// cancels, a blur commits. True while it shows.
pub fn renameField(w: *Win, c: *ui.Context, id: PaneId, e: fs.FileEntry, width: ui.Length, centered: bool) bool {
    if (!w.ui.isInlineRenaming(id, e.path)) return false;
    const p = &w.view.panes[@backingInt(id)];
    _ = centered;
    _ = c.open(.{ .width = width }, "inline-rename-input");
    // The text field's own box: the first child of this one.
    const fid = c.peekId(null);
    if (p.rename_focus) {
        c.focus = fid;
        p.rename_focus = false;
    }
    if (c.focus == fid and c.input.key == .escape) {
        c.input.key = null;
        c.changed = true;
        w.ui.cancelInlineRename();
        c.end();
        return true;
    }
    const r = ui.textField(c, &p.rename, .{ .width = .fill, .size = theme.fontSize(c, 13) });
    c.end();
    p.rename_frames += 1;
    if (r.changed) w.ui.setInlineDraft(p.rename.text()) catch {};
    if (r.submitted or (p.rename_frames > 2 and c.focus != fid)) {
        w.ui.setInlineDraft(p.rename.text()) catch {};
        glue.actions.commitRename(w);
    }
    return true;
}

/// The localized label of a group.
pub fn groupLabel(g: app.ordering.GroupId) []const u8 {
    return switch (g) {
        .kind => |s| s,
        .name => |b| if (b == .other) L.group.text(.other) else b.label(),
        .modified => |b| switch (b) {
            .today => L.group.text(.today),
            .yesterday => L.group.text(.yesterday),
            .earlier_this_week => L.group.text(.earlierThisWeek),
            .last_week => L.group.text(.lastWeek),
            .earlier_this_month => L.group.text(.earlierThisMonth),
            .last_month => L.group.text(.lastMonth),
            .earlier_this_year => L.group.text(.earlierThisYear),
            .long_time_ago => L.group.text(.longTimeAgo),
            .unspecified => L.group.text(.unspecified),
        },
        .size => |b| switch (b) {
            .unspecified => L.group.text(.unspecified),
            .empty => L.group.text(.empty),
            .tiny => L.group.text(.tiny),
            .small => L.group.text(.small),
            .medium => L.group.text(.medium),
            .large => L.group.text(.large),
            .huge => L.group.text(.huge),
        },
    };
}

/// The list's groups for pane `id` (collapsed ones as the view keeps them).
pub fn groups(w: *Win, id: PaneId) []const vlist.Group {
    const pv = &w.tabs.views[@backingInt(id)];
    const p = &w.view.panes[@backingInt(id)];
    p.groups.clearRetainingCapacity();
    const o = pv.ordered orelse return &.{};
    for (o.groups) |g| {
        const label = groupLabel(g.id);
        const collapsed = p.collapsed.contains(std.hash.Wyhash.hash(0, label));
        p.groups.append(p.gpa, .{ .label = label, .start = g.start, .count = g.len, .collapsed = collapsed }) catch return &.{};
    }
    return p.groups.items;
}

pub fn toggleGroup(w: *Win, id: PaneId, gi: usize) void {
    const p = &w.view.panes[@backingInt(id)];
    if (gi >= p.groups.items.len) return;
    const k = std.hash.Wyhash.hash(0, p.groups.items[gi].label);
    if (p.collapsed.remove(k)) return;
    p.collapsed.put(p.gpa, k, {}) catch {};
}
