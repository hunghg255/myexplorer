//! The first sheet of an XLSX workbook as a table: the workbook names it,
//! its relationships give its part, shared strings give its text. Cells
//! show their stored value (numbers and dates unformatted).
const std = @import("std");
const xml = @import("xml.zig");
const table = @import("table.zig");
const Table = @import("types.zig").Table;

const Allocator = std.mem.Allocator;

/// Reads a part of the package (owned by `arena`), null when it is missing.
pub const Parts = struct {
    ctx: *anyopaque,
    read: *const fn (ctx: *anyopaque, arena: Allocator, name: []const u8, limit: usize) anyerror!?[]const u8,

    fn get(p: Parts, arena: Allocator, name: []const u8, limit: usize) !?[]const u8 {
        return p.read(p.ctx, arena, name, limit);
    }
};

const max_part = 32 << 20;

pub fn firstSheet(arena: Allocator, parts: Parts, max_rows: usize) !Table {
    const sheet_path = try sheetPath(arena, parts);
    const sheet = (try parts.get(arena, sheet_path, max_part)) orelse return error.NoSheet;
    const strings = if (try parts.get(arena, "xl/sharedStrings.xml", max_part)) |s| try sharedStrings(arena, s) else &.{};
    return parseSheet(arena, sheet, strings, max_rows);
}

/// The part of the workbook's first sheet ("xl/worksheets/sheet1.xml" by default).
fn sheetPath(arena: Allocator, parts: Parts) ![]const u8 {
    const fallback = "xl/worksheets/sheet1.xml";
    const wb = (try parts.get(arena, "xl/workbook.xml", 1 << 20)) orelse return fallback;
    var s = xml.Scanner.init(wb);
    const rid = while (s.next()) |tok| switch (tok) {
        .open => |o| if (std.mem.eql(u8, o.local(), "sheet")) break o.attr("id") orelse return fallback,
        else => {},
    } else return fallback;
    const rels = (try parts.get(arena, "xl/_rels/workbook.xml.rels", 1 << 20)) orelse return fallback;
    s = xml.Scanner.init(rels);
    while (s.next()) |tok| switch (tok) {
        .open => |o| if (std.mem.eql(u8, o.local(), "Relationship")) {
            const id = o.attr("Id") orelse continue;
            if (!std.mem.eql(u8, id, rid)) continue;
            const target = o.attr("Target") orelse return fallback;
            if (target.len > 0 and target[0] == '/') return target[1..];
            return try std.mem.concat(arena, u8, &.{ "xl/", target });
        },
        else => {},
    };
    return fallback;
}

/// The text of each `<si>` (runs joined).
pub fn sharedStrings(arena: Allocator, src: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var cur: std.ArrayList(u8) = .empty;
    var s = xml.Scanner.init(src);
    var in_t = false;
    var in_si = false;
    var in_rph = false;
    while (s.next()) |tok| switch (tok) {
        .open => |o| {
            const n = o.local();
            if (std.mem.eql(u8, n, "si")) {
                in_si = true;
                cur = .empty;
                if (o.self_closing) {
                    try out.append(arena, "");
                    in_si = false;
                }
            } else if (std.mem.eql(u8, n, "t") and !o.self_closing) in_t = true else if (std.mem.eql(u8, n, "rPh")) in_rph = !o.self_closing;
        },
        .close => |c| {
            const n = xml.localName(c);
            if (std.mem.eql(u8, n, "t")) in_t = false else if (std.mem.eql(u8, n, "rPh")) in_rph = false else if (std.mem.eql(u8, n, "si")) {
                try out.append(arena, try cur.toOwnedSlice(arena));
                in_si = false;
            }
        },
        .text => |txt| if (in_si and in_t and !in_rph) try xml.decodeInto(arena, &cur, txt),
    };
    return out.toOwnedSlice(arena);
}

/// The column index of a cell reference ("B7" -> 1).
pub fn columnOf(ref: []const u8) ?usize {
    var col: usize = 0;
    var n: usize = 0;
    for (ref) |ch| {
        if (!std.ascii.isAlphabetic(ch)) break;
        col = col * 26 + (std.ascii.toUpper(ch) - 'A' + 1);
        n += 1;
    }
    if (n == 0) return null;
    return col - 1;
}

const Cell = struct { col: usize, kind: []const u8, value: std.ArrayList(u8) = .empty };

pub fn parseSheet(arena: Allocator, src: []const u8, strings: []const []const u8, max_rows: usize) !Table {
    var rows: std.ArrayList([]const []const u8) = .empty;
    var row: std.ArrayList([]const u8) = .empty;
    var cell: ?Cell = null;
    var in_value = false;
    var total: u32 = 0;
    var s = xml.Scanner.init(src);
    while (s.next()) |tok| switch (tok) {
        .open => |o| {
            const n = o.local();
            if (std.mem.eql(u8, n, "row")) {
                row = .empty;
                if (o.self_closing) continue;
            } else if (std.mem.eql(u8, n, "c")) {
                const col = if (o.attr("r")) |r| columnOf(r) orelse row.items.len else row.items.len;
                cell = .{ .col = col, .kind = o.attr("t") orelse "n" };
                if (o.self_closing) {
                    try putCell(arena, &row, &cell.?, strings);
                    cell = null;
                }
            } else if ((std.mem.eql(u8, n, "v") or std.mem.eql(u8, n, "t")) and !o.self_closing) in_value = cell != null;
        },
        .close => |c| {
            const n = xml.localName(c);
            if (std.mem.eql(u8, n, "v") or std.mem.eql(u8, n, "t")) {
                in_value = false;
            } else if (std.mem.eql(u8, n, "c")) {
                if (cell) |*ce| try putCell(arena, &row, ce, strings);
                cell = null;
            } else if (std.mem.eql(u8, n, "row")) {
                var empty = true;
                for (row.items) |v| if (v.len > 0) {
                    empty = false;
                };
                if (!empty) {
                    total += 1;
                    if (rows.items.len <= max_rows) try rows.append(arena, try row.toOwnedSlice(arena));
                }
            }
        },
        .text => |txt| if (in_value) if (cell) |*ce| try xml.decodeInto(arena, &ce.value, txt),
    };
    return table.fromRows(arena, rows.items, total -| 1, max_rows);
}

fn putCell(arena: Allocator, row: *std.ArrayList([]const u8), ce: *Cell, strings: []const []const u8) !void {
    if (ce.col >= Table.max_columns + 1) return;
    while (row.items.len < ce.col) try row.append(arena, "");
    const raw = ce.value.items;
    const text: []const u8 = if (std.mem.eql(u8, ce.kind, "s")) blk: {
        const i = std.fmt.parseInt(usize, std.mem.trim(u8, raw, " "), 10) catch break :blk "";
        break :blk if (i < strings.len) strings[i] else "";
    } else if (std.mem.eql(u8, ce.kind, "b"))
        (if (std.mem.eql(u8, raw, "1")) "TRUE" else "FALSE")
    else
        try arena.dupe(u8, raw);
    if (row.items.len == ce.col) try row.append(arena, text) else row.items[ce.col] = text;
}

const t = std.testing;

test "shared strings with runs and phonetic text" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const ss = try sharedStrings(arena.allocator(), "<sst><si><t>Name</t></si><si><r><t>Ri</t></r><r><t xml:space=\"preserve\">ch &amp; co</t></r><rPh><t>x</t></rPh></si><si/></sst>");
    try t.expectEqual(@as(usize, 3), ss.len);
    try t.expectEqualStrings("Rich & co", ss[1]);
    try t.expectEqualStrings("", ss[2]);
}

test "a sheet with gaps, inline strings, booleans" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const strings = [_][]const u8{ "Name", "Qty", "Apple" };
    const sheet =
        \\<worksheet><sheetData>
        \\<row r="1"><c r="A1" t="s"><v>0</v></c><c r="C1" t="s"><v>1</v></c></row>
        \\<row r="2"><c r="A2" t="s"><v>2</v></c><c r="B2" t="b"><v>1</v></c><c r="C2"><v>3.5</v></c></row>
        \\<row r="3"/>
        \\<row r="4"><c r="A4" t="inlineStr"><is><t>Pear</t></is></c></row>
        \\</sheetData></worksheet>
    ;
    const tb = try parseSheet(arena.allocator(), sheet, &strings, 200);
    try t.expectEqual(@as(usize, 3), tb.headers.len);
    try t.expectEqualStrings("", tb.headers[1]);
    try t.expectEqual(@as(u32, 2), tb.total_rows);
    try t.expectEqualStrings("Apple", tb.rows[0][0]);
    try t.expectEqualStrings("TRUE", tb.rows[0][1]);
    try t.expectEqualStrings("3.5", tb.rows[0][2]);
    try t.expectEqualStrings("Pear", tb.rows[1][0]);
    try t.expectEqual(@as(?usize, 27), columnOf("AB12"));
}
