//! CSV/TSV tables (VeloFiles' `table.rs`): an RFC-4180 state machine
//! (quotes, `""` escapes, CRLF, blank rows skipped), at most 24 columns
//! and `max_rows` rows, plus delimiter sniffing for `.csv` files written
//! with `;`, tabs or `|`.
const std = @import("std");
const Table = @import("types.zig").Table;

const Allocator = std.mem.Allocator;

/// The delimiter of `content`: the candidate found the same number of
/// times (and at least once) on most of the first lines, outside quotes.
pub fn sniffDelimiter(content: []const u8, default: u8) u8 {
    const candidates = [_]u8{ ',', '\t', ';', '|' };
    var counts: [candidates.len][8]u32 = @splat(@splat(0));
    var line: usize = 0;
    var in_quotes = false;
    for (content) |ch| {
        if (line >= 8) break;
        if (ch == '"') in_quotes = !in_quotes;
        if (in_quotes) continue;
        if (ch == '\n') {
            line += 1;
            continue;
        }
        for (candidates, 0..) |d, i| {
            if (ch == d) counts[i][line] += 1;
        }
    }
    const lines = @max(1, @min(line + 1, 8));
    var best = default;
    var best_score: u32 = 0;
    for (candidates, 0..) |d, i| {
        const first = counts[i][0];
        if (first == 0) continue;
        var same: u32 = 0;
        for (counts[i][0..lines]) |n| {
            if (n == first) same += 1;
        }
        const s = same * 1000 + first;
        if (s > best_score or (s == best_score and d == default)) {
            best = d;
            best_score = s;
        }
    }
    return best;
}

/// The rows of `content`, cells in `arena`.
pub fn parseRows(arena: Allocator, content: []const u8, delimiter: u8, limit_rows: usize) !std.ArrayList([]const []const u8) {
    var rows: std.ArrayList([]const []const u8) = .empty;
    var row: std.ArrayList([]const u8) = .empty;
    var cell: std.ArrayList(u8) = .empty;
    var in_quotes = false;
    var i: usize = 0;
    while (i < content.len) : (i += 1) {
        const ch = content[i];
        if (in_quotes) {
            if (ch == '"') {
                if (i + 1 < content.len and content[i + 1] == '"') {
                    i += 1;
                    try cell.append(arena, '"');
                } else in_quotes = false;
            } else try cell.append(arena, ch);
        } else if (ch == '"' and cell.items.len == 0) {
            in_quotes = true;
        } else if (ch == delimiter) {
            try row.append(arena, try cell.toOwnedSlice(arena));
        } else if (ch == '\r' or ch == '\n') {
            if (ch == '\r' and i + 1 < content.len and content[i + 1] == '\n') i += 1;
            try row.append(arena, try cell.toOwnedSlice(arena));
            if (!(row.items.len == 1 and row.items[0].len == 0)) {
                try rows.append(arena, try row.toOwnedSlice(arena));
                if (rows.items.len > limit_rows) return rows;
            } else row.clearRetainingCapacity();
        } else try cell.append(arena, ch);
    }
    if (cell.items.len > 0 or row.items.len > 0) {
        try row.append(arena, try cell.toOwnedSlice(arena));
        try rows.append(arena, try row.toOwnedSlice(arena));
    }
    return rows;
}

/// Counts data rows past what was parsed, cheaply (newlines outside quotes).
fn countRows(content: []const u8) u32 {
    var n: u32 = 0;
    var in_quotes = false;
    var has = false;
    for (content) |ch| {
        if (ch == '"') in_quotes = !in_quotes;
        if (in_quotes) continue;
        if (ch == '\n') {
            if (has) n += 1;
            has = false;
        } else if (ch != '\r') has = true;
    }
    if (has) n += 1;
    return n;
}

/// A table of rows: the first is the header; rows padded or cut to its width.
pub fn fromRows(arena: Allocator, all: []const []const []const u8, total_rows: u32, max_rows: usize) !Table {
    if (all.len == 0) return .{ .headers = &.{}, .rows = &.{}, .total_rows = 0, .truncated = false };
    var truncated = false;
    var headers = all[0];
    if (headers.len > Table.max_columns) {
        headers = headers[0..Table.max_columns];
        truncated = true;
    }
    const cols = @max(headers.len, 1);
    const data = all[1..];
    if (total_rows > max_rows or data.len > max_rows) truncated = true;
    const n = @min(data.len, max_rows);
    const rows = try arena.alloc([]const []const u8, n);
    for (rows, data[0..n]) |*r, src| {
        if (src.len >= cols) {
            r.* = src[0..cols];
        } else {
            const padded = try arena.alloc([]const u8, cols);
            @memcpy(padded[0..src.len], src);
            @memset(padded[src.len..], "");
            r.* = padded;
        }
    }
    return .{ .headers = headers, .rows = rows, .total_rows = total_rows, .truncated = truncated };
}

/// VeloFiles' `parse_delimited_table`.
pub fn parseDelimited(arena: Allocator, content: []const u8, delimiter: u8, max_rows: usize) !Table {
    const rows = try parseRows(arena, content, delimiter, max_rows + 1);
    const parsed_all = rows.items.len <= max_rows + 1;
    const total: u32 = if (parsed_all and rows.items.len <= max_rows) @intCast(rows.items.len -| 1) else countRows(content) -| 1;
    return fromRows(arena, rows.items, total, max_rows);
}

const t = std.testing;

test "quotes, escapes, CRLF, blank rows, padding" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const tb = try parseDelimited(arena.allocator(), "name,note\r\n\"Lee, Ann\",\"said \"\"hi\"\"\"\r\n\r\nBob\n\"multi\nline\",x,extra\n", ',', 200);
    try t.expectEqual(@as(usize, 2), tb.headers.len);
    try t.expectEqual(@as(u32, 3), tb.total_rows);
    try t.expectEqualStrings("Lee, Ann", tb.rows[0][0]);
    try t.expectEqualStrings("said \"hi\"", tb.rows[0][1]);
    try t.expectEqualStrings("Bob", tb.rows[1][0]);
    try t.expectEqualStrings("", tb.rows[1][1]);
    try t.expectEqualStrings("multi\nline", tb.rows[2][0]);
    try t.expectEqual(@as(usize, 2), tb.rows[2].len);
    try t.expect(!tb.truncated);
}

test "row and column caps" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    var src: std.ArrayList(u8) = .empty;
    for (0..30) |i| try src.print(arena.allocator(), "c{d},", .{i});
    try src.appendSlice(arena.allocator(), "\n");
    for (0..10) |i| try src.print(arena.allocator(), "{d}\n", .{i});
    const tb = try parseDelimited(arena.allocator(), src.items, ',', 4);
    try t.expectEqual(@as(usize, 24), tb.headers.len);
    try t.expectEqual(@as(usize, 4), tb.rows.len);
    try t.expectEqual(@as(u32, 10), tb.total_rows);
    try t.expect(tb.truncated);
    const empty = try parseDelimited(arena.allocator(), "", ',', 4);
    try t.expectEqual(@as(usize, 0), empty.headers.len);
}

test "delimiter sniffing" {
    try t.expectEqual(@as(u8, ';'), sniffDelimiter("a;b;c\n1;2,5;3\n", ','));
    try t.expectEqual(@as(u8, '\t'), sniffDelimiter("a\tb\n1\t2\n", ','));
    try t.expectEqual(@as(u8, ','), sniffDelimiter("a,b\n\"x;y\",2\n", ','));
    try t.expectEqual(@as(u8, ','), sniffDelimiter("single column\nvalue\n", ','));
    try t.expectEqual(@as(u8, '|'), sniffDelimiter("a|b|c\n1|2|3", ','));
}
