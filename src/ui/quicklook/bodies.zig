//! Quick Look's bodies for text: code and plain text in the read-only code
//! editor (line numbers, highlighting, Wrap), Markdown with its local
//! pictures, tables (CSV, TSV, XLSX), the summary card of folders and
//! binaries, and the loading, failure and password states.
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

const password_required = "ARCHIVE_PASSWORD_REQUIRED:";
const password_invalid = "ARCHIVE_INVALID_PASSWORD:";

pub fn centered(c: *ui.Context, gap: f32) void {
    _ = c.open(.{ .width = .fill, .height = .fill, .align_items = .center, .justify = .center, .gap = gap, .padding = .all(32) }, null);
}

pub fn loading(c: *ui.Context, label: []const u8) void {
    centered(c, 8);
    ui.text(c, label, .{ .size = theme.fontSize(c, 13), .color = c.theme.muted });
    c.end();
}

pub fn failed(c: *ui.Context, err: anyerror) void {
    centered(c, 12);
    icons.icon(c, "alert-circle", .{ .size = 28, .tone = .warning });
    ui.text(c, L.nativeErrors.t(c, .readFailed, .{ .@"error" = @import("../../glue/native_errors.zig").errorText(err) }), .{ .size = theme.fontSize(c, 13), .color = c.theme.muted, .wrap = true });
    c.end();
}

/// Whether the preview's note asks for the archive's password: null when
/// it doesn't, else whether the password given was wrong.
pub fn passwordNote(note: []const u8) ?bool {
    if (std.mem.startsWith(u8, note, password_required)) return false;
    if (std.mem.startsWith(u8, note, password_invalid)) return true;
    return null;
}

pub fn passwordInvalid(s: *const State) bool {
    const p = s.ready() orelse return false;
    return passwordNote(p.note) orelse false;
}

/// The lock card of an encrypted archive's entry; true when "Enter
/// password" is pressed.
pub fn password(c: *ui.Context, e: fs.FileEntry, invalid: bool) bool {
    const th = c.theme;
    centered(c, 16);
    _ = c.open(.{ .width = .{ .px = 64 }, .height = .{ .px = 64 }, .radius = 16, .border = th.border, .background = th.surface, .align_items = .center, .justify = .center }, null);
    icons.icon(c, "lock", .{ .size = 28, .tone = .muted });
    c.end();
    _ = c.open(.{ .align_items = .center, .gap = 4 }, null);
    ui.text(c, if (invalid) L.dialogs.text(.wrongPasswordTitle) else L.dialogs.text(.encryptedArchiveTitle), .{ .size = theme.fontSize(c, 15), .weight = .semibold });
    ui.text(c, e.name, .{ .size = theme.fontSize(c, 12), .color = th.muted });
    c.end();
    const pressed = ui.button(c, L.dialogs.text(.enterPasswordAction), .{ .size = theme.fontSize(c, 12), .variant = .primary }).clicked;
    c.end();
    return pressed;
}

/// Folders and binaries: the entry's icon, name, kind, size or item count,
/// modified date and path, and why a richer preview failed.
pub fn summary(c: *ui.Context, e: fs.FileEntry, kind: []const u8, p: *const preview.Preview, tz_min: i32) void {
    const th = c.theme;
    centered(c, 16);
    _ = c.open(.{ .width = .{ .px = 96 }, .height = .{ .px = 96 }, .radius = 16, .border = th.border, .background = th.surface, .align_items = .center, .justify = .center }, null);
    const fi = icons.forFile(e.name, e.is_dir, icons.kindOf(e.kind));
    icons.icon(c, fi.name, .{ .size = 52, .tone = fi.tone });
    c.end();
    _ = c.open(.{ .align_items = .center, .gap = 4 }, null);
    ui.text(c, e.name, .{ .size = theme.fontSize(c, 15), .weight = .semibold });
    var b1: [32]u8 = undefined;
    var b2: [32]u8 = undefined;
    const amount = if (e.is_dir)
        (if (p.child_count == 1) L.statusBar.text(.countSingle) else L.statusBar.t(c, .countMany, .{ .count = c.print("{d}", .{p.child_count}) }))
    else
        app.format.bytes(&b1, e.size);
    const modified = L.quickLook.t(c, .modified, .{ .date = app.format.date(&b2, e.modified_ms, tz_min) });
    ui.text(c, c.print("{s} • {s} • {s}", .{ kind, amount, modified }), .{ .size = theme.fontSize(c, 12), .color = th.muted });
    _ = c.open(.{ .padding = .{ .top = 4 }, .selectable = true }, null);
    ui.text(c, e.path, .{ .size = theme.fontSize(c, 12), .color = th.muted, .mono = true, .wrap = true });
    c.end();
    if (p.note.len > 0 and !e.is_dir) ui.text(c, p.note, .{ .size = theme.fontSize(c, 11), .color = th.muted.alpha(0.8), .wrap = true });
    c.end();
    c.end();
}

/// Code and text: the read-only editor with line numbers, over a notice
/// when only the first 512 KB were read.
pub fn code(c: *ui.Context, s: *State, p: *const preview.Preview, e: fs.FileEntry) void {
    const th = c.theme;
    if (p.truncated) truncatedNotice(c, p.total_bytes, e.size);
    const ed = &(s.editor orelse return);
    ed.wrap = s.wrap;
    ed.background = theme.tokens(c).popover;
    _ = c.open(.{ .width = .fill, .height = .fill, .grow = 1 }, "ql-code");
    _ = ui.codeEditor(c, ed, .{ .size = theme.fontSize(c, 12.5), .current_line = false, .leading = 1.5 });
    c.end();
    _ = th;
}

fn truncatedNotice(c: *ui.Context, total: u64, size: u64) void {
    const th = c.theme;
    var b: [32]u8 = undefined;
    _ = c.open(.{ .direction = .row, .width = .fill, .height = .{ .px = 28 }, .align_items = .center, .padding = .xy(16, 0), .background = th.surface }, null);
    ui.text(c, L.quickLook.t(c, .truncatedNotice, .{ .size = app.format.bytes(&b, @max(total, size)) }), .{ .size = theme.fontSize(c, 12), .color = th.muted });
    c.end();
    _ = c.leaf(.{ .width = .fill, .height = .{ .px = 1 }, .background = th.border }, .none, null);
}

const ImageCtx = struct {
    images: []const preview.MarkdownImage,

    fn read(ctx: *anyopaque, c: *ui.Context, url: []const u8) ?ui.MarkdownImage {
        _ = c;
        const self: *const ImageCtx = @ptrCast(@alignCast(ctx));
        for (self.images) |im| if (std.mem.eql(u8, im.url, url)) return .{ .key = im.url, .bytes = im.png };
        return null;
    }
};

/// Markdown, rendered, with the pictures beside it the preview read.
pub fn markdown(c: *ui.Context, s: *State, p: *const preview.Preview) void {
    const ctx = c.alloc().create(ImageCtx) catch return;
    ctx.* = .{ .images = p.md_images };
    _ = c.open(.{ .width = .fill, .height = .fill, .scroll = true, .padding = .all(20) }, "ql-markdown");
    _ = ui.markdown(c, p.content, .{
        .state = if (s.md) |*m| m else null,
        .size = theme.fontSize(c, 14),
        .images = .{ .ctx = ctx, .read = ImageCtx.read },
    });
    c.end();
}

const col_width: f32 = 160;

/// A table: a summary line, then "Col N" or the header row over the rows,
/// scrolling both ways.
pub fn table(c: *ui.Context, p: *const preview.Preview) void {
    const th = c.theme;
    const t = p.table orelse return;
    const cols = t.headers.len;
    const sz = theme.fontSize(c, 12);
    _ = c.open(.{ .direction = .row, .width = .fill, .height = .{ .px = 30 }, .align_items = .center, .gap = 12, .padding = .xy(16, 0), .background = th.surface }, null);
    ui.text(c, L.quickLook.t(c, .tableSummary, .{ .cols = c.print("{d}", .{cols}), .rows = c.print("{d}", .{t.total_rows}) }), .{ .size = sz, .color = th.muted });
    if (t.truncated) ui.text(c, L.quickLook.t(c, .tableTruncated, .{ .rows = c.print("{d}", .{t.rows.len}) }), .{ .size = sz, .color = th.muted });
    c.end();
    _ = c.leaf(.{ .width = .fill, .height = .{ .px = 1 }, .background = th.border }, .none, null);
    const outer = c.open(.{ .direction = .row, .width = .fill, .height = .fill, .grow = 1, .scroll = true }, "ql-table");
    c.describe(c.node(outer).id, .{ .role = .table, .label = L.quickLook.text(.tableA11y) });
    _ = c.open(.{ .height = .fill }, null);
    // Header: the sheet's first row, or "Col N" where a header is empty.
    _ = c.open(.{ .direction = .row, .background = th.surface }, null);
    for (t.headers, 0..) |h, i| {
        c.next_key_int = i;
        cell(c, if (h.len > 0) h else L.quickLook.t(c, .tableCol, .{ .index = c.print("{d}", .{i + 1}) }), true, sz);
    }
    c.end();
    _ = c.leaf(.{ .width = .{ .px = col_width * @as(f32, @floatFromInt(@max(cols, 1))) }, .height = .{ .px = 1 }, .background = th.border }, .none, null);
    _ = c.open(.{ .height = .fill, .grow = 1, .scroll = true }, "ql-table-rows");
    for (t.rows, 0..) |row, ri| {
        c.next_key_int = ri;
        _ = c.open(.{ .direction = .row, .background = if (ri % 2 == 1) th.surface.alpha(0.5) else null }, null);
        for (0..cols) |ci| {
            c.next_key_int = ci;
            cell(c, if (ci < row.len) row[ci] else "", false, sz);
        }
        c.end();
    }
    c.end();
    c.end();
    c.end();
}

fn cell(c: *ui.Context, str: []const u8, head: bool, sz: f32) void {
    _ = c.open(.{ .width = .{ .px = col_width }, .padding = .xy(10, 5), .border = null }, null);
    const style: ui.TextStyle = .{ .size = sz, .weight = if (head) .semibold else .regular, .color = if (head) c.theme.text else null };
    // One line per cell: line breaks show as spaces.
    var line = str;
    if (std.mem.findAny(u8, str, "\r\n") != null) if (c.alloc().dupe(u8, str)) |d| {
        for (d) |*ch| if (ch.* == '\r' or ch.* == '\n') {
            ch.* = ' ';
        };
        line = d;
    } else |_| {};
    common.fitText(c, line, style, col_width - 20);
    c.end();
}
