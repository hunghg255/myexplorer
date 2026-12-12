//! Entry order of a pane (VeloFiles' sortEntries/groupEntries/orderPaneEntries):
//! search filter, Explorer sort (folders first ascending, last descending),
//! and Explorer group buckets.
const std = @import("std");
const types = @import("../core/fs/types.zig");
const str = @import("strings.zig");
const natural = @import("natural.zig");
const format = @import("format.zig");
const FileEntry = types.FileEntry;
const Allocator = std.mem.Allocator;

pub const SortKey = enum { name, modified, kind, size };
pub const SortDir = enum { asc, desc };
pub const GroupBy = enum { none, name, modified, kind, size };

/// Recursive folder size, from the folder size cache.
pub const SizeLookup = struct {
    ctx: *const anyopaque,
    get: *const fn (ctx: *const anyopaque, e: FileEntry) ?u64,

    fn of(l: ?SizeLookup, e: FileEntry) ?u64 {
        if (!e.is_dir) return e.size;
        const s = l orelse return null;
        return s.get(s.ctx, e);
    }
};

/// File name order; the default is `natural.order`. On Windows the core may
/// supply the OS collation (logical + Pinyin).
pub const NameOrder = struct {
    ctx: ?*const anyopaque = null,
    cmp: *const fn (ctx: ?*const anyopaque, a: []const u8, b: []const u8) std.math.Order = naturalCmp,

    fn naturalCmp(_: ?*const anyopaque, a: []const u8, b: []const u8) std.math.Order {
        return natural.order(a, b);
    }
};

pub const Options = struct {
    sort_key: SortKey = .name,
    sort_dir: SortDir = .asc,
    group_by: GroupBy = .none,
    folder_size: ?SizeLookup = null,
    names: NameOrder = .{},
    kind_labels: format.KindLabels = .english,
    /// For the date buckets.
    now_ms: i64 = 0,
    tz_min: i32 = 0,
};

/// Entries whose name contains `query` (trimmed, ASCII case-insensitive).
pub fn filter(gpa: Allocator, entries: []const FileEntry, query: []const u8) ![]FileEntry {
    const q = str.trim(query);
    var out: std.ArrayList(FileEntry) = .empty;
    errdefer out.deinit(gpa);
    for (entries) |e| if (q.len == 0 or str.containsIgnoreCase(e.name, q)) try out.append(gpa, e);
    return out.toOwnedSlice(gpa);
}

const SortCtx = struct {
    o: *const Options,

    fn lessThan(c: SortCtx, a: FileEntry, b: FileEntry) bool {
        const factor: i2 = if (c.o.sort_dir == .asc) 1 else -1;
        if (a.is_dir != b.is_dir) return (a.is_dir) == (factor == 1);
        var cmp: std.math.Order = .eq;
        switch (c.o.sort_key) {
            .name => cmp = c.o.names.cmp(c.o.names.ctx, a.name, b.name),
            .modified => cmp = std.math.order(a.modified_ms, b.modified_ms),
            .size => {
                const sa: i128 = if (SizeLookup.of(c.o.folder_size, a)) |s| s else -1;
                const sb: i128 = if (SizeLookup.of(c.o.folder_size, b)) |s| s else -1;
                cmp = std.math.order(sa, sb);
            },
            .kind => {
                var ba: [80]u8 = undefined;
                var bb: [80]u8 = undefined;
                cmp = std.ascii.orderIgnoreCase(c.o.kind_labels.label(&ba, a), c.o.kind_labels.label(&bb, b));
            },
        }
        if (cmp != .eq) return if (factor == 1) cmp == .lt else cmp == .gt;
        return c.o.names.cmp(c.o.names.ctx, a.name, b.name) == .lt;
    }
};

/// Sorts in place (stable).
pub fn sort(entries: []FileEntry, o: Options) void {
    std.mem.sort(FileEntry, entries, SortCtx{ .o = &o }, SortCtx.lessThan);
}

pub const NameBucket = enum(u8) {
    digits,
    a_h,
    i_p,
    q_z,
    other,
    pub fn label(b: NameBucket) []const u8 {
        return switch (b) {
            .digits => "0–9",
            .a_h => "A–H",
            .i_p => "I–P",
            .q_z => "Q–Z",
            .other => "Other",
        };
    }
};

pub const ModifiedBucket = enum(u8) {
    today,
    yesterday,
    earlier_this_week,
    last_week,
    earlier_this_month,
    last_month,
    earlier_this_year,
    long_time_ago,
    unspecified,
    pub fn label(b: ModifiedBucket) []const u8 {
        return switch (b) {
            .today => "Today",
            .yesterday => "Yesterday",
            .earlier_this_week => "Earlier this week",
            .last_week => "Last week",
            .earlier_this_month => "Earlier this month",
            .last_month => "Last month",
            .earlier_this_year => "Earlier this year",
            .long_time_ago => "A long time ago",
            .unspecified => "Unspecified",
        };
    }
};

pub const SizeBucket = enum(u8) {
    unspecified,
    empty,
    tiny,
    small,
    medium,
    large,
    huge,
    pub fn label(b: SizeBucket) []const u8 {
        return switch (b) {
            .unspecified => "Unspecified",
            .empty => "Empty (0 B)",
            .tiny => "Tiny (0 – 16 KB)",
            .small => "Small (16 KB – 1 MB)",
            .medium => "Medium (1 MB – 128 MB)",
            .large => "Large (128 MB – 1 GB)",
            .huge => "Huge (> 1 GB)",
        };
    }
};

pub fn nameBucket(name: []const u8) NameBucket {
    const t = str.trim(name);
    if (t.len == 0) return .other;
    const c = std.ascii.toUpper(t[0]);
    if (c >= '0' and c <= '9') return .digits;
    if (c >= 'A' and c <= 'H') return .a_h;
    if (c >= 'I' and c <= 'P') return .i_p;
    if (c >= 'Q' and c <= 'Z') return .q_z;
    return .other;
}

pub fn modifiedBucket(ms: i64, now_ms: i64, tz_min: i32) ModifiedBucket {
    if (ms == 0) return .unspecified;
    const now = format.Local.of(now_ms, tz_min);
    const today = format.localMidnightMs(now.days, tz_min);
    const d = format.day_ms;
    if (ms >= today) return .today;
    if (ms >= today - d) return .yesterday;
    const week = today - @as(i64, now.weekday) * d;
    if (ms >= week) return .earlier_this_week;
    if (ms >= week - 7 * d) return .last_week;
    const y = now.date.year;
    const m: i32 = now.date.month;
    if (ms >= format.localMidnightMs(format.daysFromCivil(y, m, 1), tz_min)) return .earlier_this_month;
    if (ms >= format.localMidnightMs(format.daysFromCivil(y, m - 1, 1), tz_min)) return .last_month;
    if (ms >= format.localMidnightMs(format.daysFromCivil(y, 1, 1), tz_min)) return .earlier_this_year;
    return .long_time_ago;
}

pub fn sizeBucket(e: FileEntry, lookup: ?SizeLookup) SizeBucket {
    const b = SizeLookup.of(lookup, e) orelse return .unspecified;
    if (b == 0) return .empty;
    if (b <= 16 * 1024) return .tiny;
    if (b <= 1024 * 1024) return .small;
    if (b <= 128 * 1024 * 1024) return .medium;
    if (b <= 1024 * 1024 * 1024) return .large;
    return .huge;
}

pub const GroupId = union(enum) {
    name: NameBucket,
    modified: ModifiedBucket,
    size: SizeBucket,
    /// The kind label (owned by `Ordered`).
    kind: []const u8,

    /// The English label (views localize name/modified/size buckets by tag).
    pub fn label(g: GroupId) []const u8 {
        return switch (g) {
            .name => |b| b.label(),
            .modified => |b| b.label(),
            .size => |b| b.label(),
            .kind => |s| s,
        };
    }
};

pub const Group = struct { id: GroupId, start: usize, len: usize };

/// A pane's visible entries in display order, and their groups (empty when not grouped).
pub const Ordered = struct {
    arena: std.heap.ArenaAllocator,
    entries: []FileEntry,
    groups: []Group,

    pub fn deinit(o: *Ordered) void {
        o.arena.deinit();
    }

    pub fn groupItems(o: *const Ordered, g: Group) []const FileEntry {
        return o.entries[g.start..][0..g.len];
    }
};

fn bucketIndex(comptime E: type, b: E, reverse: bool) usize {
    const i = @backingInt(b);
    const n = @typeInfo(E).@"enum".field_names.len;
    return if (reverse) n - 1 - i else i;
}

/// Regroups sorted entries into buckets, keeping order within a bucket.
/// `group_dir` reverses the bucket order (desc for name/size, asc for modified).
fn groupInto(arena: Allocator, sorted: []const FileEntry, o: Options, group_dir: ?SortDir) !Ordered {
    var groups: std.ArrayList(Group) = .empty;
    var out = try arena.alloc(FileEntry, sorted.len);
    if (o.group_by == .kind) {
        var labels: std.ArrayList([]const u8) = .empty;
        var buf: [80]u8 = undefined;
        for (sorted) |e| {
            const l = o.kind_labels.label(&buf, e);
            for (labels.items) |x| {
                if (std.mem.eql(u8, x, l)) break;
            } else try labels.append(arena, try arena.dupe(u8, l));
        }
        const Lc = struct {
            folder: []const u8,
            desc: bool,
            fn lt(c: @This(), a: []const u8, b: []const u8) bool {
                const fa = std.mem.eql(u8, a, c.folder);
                const fb = std.mem.eql(u8, b, c.folder);
                if (fa != fb) return fa != c.desc;
                const ord = std.ascii.orderIgnoreCase(a, b);
                return if (c.desc) ord == .gt else ord == .lt;
            }
        };
        std.mem.sort([]const u8, labels.items, Lc{ .folder = o.kind_labels.folder, .desc = group_dir == .desc }, Lc.lt);
        var n: usize = 0;
        for (labels.items) |l| {
            const start = n;
            for (sorted) |e| if (std.mem.eql(u8, o.kind_labels.label(&buf, e), l)) {
                out[n] = e;
                n += 1;
            };
            try groups.append(arena, .{ .id = .{ .kind = l }, .start = start, .len = n - start });
        }
        return .{ .arena = undefined, .entries = out, .groups = try groups.toOwnedSlice(arena) };
    }
    const nb = 9;
    var bucket_of = try arena.alloc(u8, sorted.len);
    for (sorted, 0..) |e, i| bucket_of[i] = @intCast(switch (o.group_by) {
        .name => bucketIndex(NameBucket, nameBucket(e.name), group_dir == .desc),
        .modified => bucketIndex(ModifiedBucket, modifiedBucket(e.modified_ms, o.now_ms, o.tz_min), group_dir == .asc),
        .size => bucketIndex(SizeBucket, sizeBucket(e, o.folder_size), group_dir == .desc),
        .none, .kind => unreachable,
    });
    var n: usize = 0;
    for (0..nb) |b| {
        const start = n;
        for (sorted, 0..) |e, i| if (bucket_of[i] == b) {
            out[n] = e;
            n += 1;
        };
        if (n == start) continue;
        const id: GroupId = switch (o.group_by) {
            .name => .{ .name = @fromBackingInt(@as(u8, @intCast(if (group_dir == .desc) 4 - b else b))) },
            .modified => .{ .modified = @fromBackingInt(@as(u8, @intCast(if (group_dir == .asc) 8 - b else b))) },
            .size => .{ .size = @fromBackingInt(@as(u8, @intCast(if (group_dir == .desc) 6 - b else b))) },
            .none, .kind => unreachable,
        };
        try groups.append(arena, .{ .id = id, .start = start, .len = n - start });
    }
    return .{ .arena = undefined, .entries = out, .groups = try groups.toOwnedSlice(arena) };
}

/// Groups already sorted entries; `group_dir` as in VeloFiles' groupEntries.
pub fn group(gpa: Allocator, sorted: []const FileEntry, o: Options, group_dir: ?SortDir) !Ordered {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    if (o.group_by == .none or sorted.len == 0) {
        const copy = try arena.allocator().dupe(FileEntry, sorted);
        return .{ .arena = arena, .entries = copy, .groups = &.{} };
    }
    var r = try groupInto(arena.allocator(), sorted, o, group_dir);
    r.arena = arena;
    return r;
}

/// Filter, sort, group: the visible entries of a pane. The group order follows
/// the sort direction when grouping by the sort key (as the list view shows it).
pub fn orderEntries(gpa: Allocator, list: []const FileEntry, query: []const u8, o: Options) !Ordered {
    const filtered = try filter(gpa, list, query);
    defer gpa.free(filtered);
    sort(filtered, o);
    const same = switch (o.group_by) {
        .name => o.sort_key == .name,
        .modified => o.sort_key == .modified,
        .kind => o.sort_key == .kind,
        .size => o.sort_key == .size,
        .none => false,
    };
    return group(gpa, filtered, o, if (same) o.sort_dir else null);
}

test {
    _ = @import("ordering_test.zig");
}
