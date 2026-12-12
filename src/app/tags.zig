//! Finder-style colored file tags (VeloFiles `tags.ts`), saved as
//! `explorer.tags.v1`: {"<key>":{"path":"C:\\a","tags":["red"]}}.
const std = @import("std");
const types = @import("../core/fs/types.zig");
const persist = @import("persist.zig");
const Allocator = std.mem.Allocator;

pub const Color = enum(u8) {
    red,
    orange,
    yellow,
    green,
    blue,
    purple,

    pub fn label(c: Color) []const u8 {
        return switch (c) {
            .red => "Red",
            .orange => "Orange",
            .yellow => "Yellow",
            .green => "Green",
            .blue => "Blue",
            .purple => "Purple",
        };
    }

    /// 0xRRGGBB.
    pub fn rgb(c: Color) u24 {
        return switch (c) {
            .red => 0xef4444,
            .orange => 0xf97316,
            .yellow => 0xeab308,
            .green => 0x22c55e,
            .blue => 0x3b82f6,
            .purple => 0xa855f7,
        };
    }
};

pub const all_colors = std.enums.values(Color);
pub const view_prefix = types.virtual.tag;

/// `tag://red` (static string).
pub fn viewPath(c: Color) []const u8 {
    return switch (c) {
        inline else => |x| view_prefix ++ @tagName(x),
    };
}

pub fn colorFromPath(path: []const u8) ?Color {
    if (!std.mem.startsWith(u8, path, view_prefix)) return null;
    const raw = std.mem.trim(u8, path[view_prefix.len..], " \t\r\n");
    var buf: [8]u8 = undefined;
    if (raw.len > buf.len) return null;
    return std.meta.stringToEnum(Color, std.ascii.lowerString(&buf, raw));
}

/// Tags of one path, in the order they were added.
pub const Set = struct {
    buf: [6]Color = undefined,
    len: u8 = 0,

    pub fn slice(s: *const Set) []const Color {
        return s.buf[0..s.len];
    }
    pub fn has(s: *const Set, c: Color) bool {
        return std.mem.findScalar(Color, s.slice(), c) != null;
    }
    pub fn add(s: *Set, c: Color) void {
        if (s.has(c)) return;
        s.buf[s.len] = c;
        s.len += 1;
    }
    pub fn remove(s: *Set, c: Color) void {
        const i = std.mem.findScalar(Color, s.slice(), c) orelse return;
        std.mem.copyForwards(Color, s.buf[i .. s.len - 1], s.buf[i + 1 .. s.len]);
        s.len -= 1;
    }
};

pub const Record = struct { path: []const u8, tags: Set };

/// Lowercase, `/` → `\`, trailing separators dropped (except roots like `c:\`). Caller frees.
pub fn normalizeKey(gpa: Allocator, path: []const u8) ![]u8 {
    const trimmed = std.mem.trim(u8, path, " \t\r\n");
    const out = try gpa.alloc(u8, trimmed.len);
    for (trimmed, out) |c, *o| o.* = if (c == '/') '\\' else std.ascii.toLower(c);
    var n = out.len;
    if (n > 3) while (n > 0 and out[n - 1] == '\\') : (n -= 1) {};
    return gpa.realloc(out, n);
}

pub const Tags = struct {
    gpa: Allocator,
    map: std.StringArrayHashMapUnmanaged(Record) = .empty,
    version: u32 = 0,
    /// Set on every change; the caller saves and clears it.
    dirty: bool = false,

    pub fn init(gpa: Allocator) Tags {
        return .{ .gpa = gpa };
    }

    pub fn deinit(t: *Tags) void {
        t.clear();
        t.map.deinit(t.gpa);
    }

    fn clear(t: *Tags) void {
        for (t.map.keys(), t.map.values()) |k, r| {
            t.gpa.free(k);
            t.gpa.free(r.path);
        }
        t.map.clearRetainingCapacity();
    }

    fn changed(t: *Tags) void {
        t.version +%= 1;
        t.dirty = true;
    }

    pub fn forPath(t: *const Tags, path: []const u8) []const Color {
        var buf: [1024]u8 = undefined;
        var fba: std.heap.FixedBufferAllocator = .init(&buf);
        const key = normalizeKey(fba.allocator(), path) catch return &.{};
        const r = t.map.getPtr(key) orelse return &.{};
        return r.tags.slice();
    }

    pub fn hasTag(t: *const Tags, path: []const u8, c: Color) bool {
        return std.mem.findScalar(Color, t.forPath(path), c) != null;
    }

    /// Stores `tags` for `raw_path` (removes the entry when empty).
    fn put(t: *Tags, raw_path: []const u8, tags: Set) !void {
        const key = try normalizeKey(t.gpa, raw_path);
        if (key.len == 0) return t.gpa.free(key);
        if (tags.len == 0) {
            defer t.gpa.free(key);
            if (t.map.fetchOrderedRemove(key)) |kv| {
                t.gpa.free(kv.key);
                t.gpa.free(kv.value.path);
            }
            return;
        }
        const path = t.gpa.dupe(u8, raw_path) catch |e| {
            t.gpa.free(key);
            return e;
        };
        const gop = t.map.getOrPut(t.gpa, key) catch |e| {
            t.gpa.free(key);
            t.gpa.free(path);
            return e;
        };
        if (gop.found_existing) {
            t.gpa.free(key);
            t.gpa.free(gop.value_ptr.path);
        }
        gop.value_ptr.* = .{ .path = path, .tags = tags };
    }

    fn current(t: *const Tags, path: []const u8) Set {
        var s: Set = .{};
        for (t.forPath(path)) |c| s.add(c);
        return s;
    }

    /// Adds `c` where missing; returns how many paths gained it.
    pub fn addTag(t: *Tags, path_list: []const []const u8, c: Color) !usize {
        var added: usize = 0;
        for (path_list) |p| {
            var s = t.current(p);
            if (s.has(c) or std.mem.trim(u8, p, " \t\r\n").len == 0) continue;
            s.add(c);
            try t.put(p, s);
            added += 1;
        }
        if (added > 0) t.changed();
        return added;
    }

    /// Removes `c` when every path has it, else adds it to all.
    pub fn toggleTag(t: *Tags, path_list: []const []const u8, c: Color) !void {
        if (path_list.len == 0) return;
        const all_have = for (path_list) |p| {
            if (!t.hasTag(p, c)) break false;
        } else true;
        for (path_list) |p| {
            var s = t.current(p);
            if (all_have) s.remove(c) else s.add(c);
            try t.put(p, s);
        }
        t.changed();
    }

    pub fn clearTags(t: *Tags, path_list: []const []const u8) !void {
        var any = false;
        for (path_list) |p| {
            const key = try normalizeKey(t.gpa, p);
            defer t.gpa.free(key);
            if (t.map.fetchOrderedRemove(key)) |kv| {
                t.gpa.free(kv.key);
                t.gpa.free(kv.value.path);
                any = true;
            }
        }
        if (any) t.changed();
    }

    /// After a move: tags of moved paths and of everything below them follow
    /// to the destination paths the file system reported.
    pub fn migrateMoved(t: *Tags, pairs: []const types.TransferPair) !void {
        const gpa = t.gpa;
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var moves: std.StringHashMapUnmanaged([]const u8) = .empty;
        for (pairs) |pr| try moves.put(a, try normalizeKey(a, pr.from), pr.to);
        const Move = struct { old_key: []const u8, path: []const u8, tags: Set };
        var relocated: std.ArrayList(Move) = .empty;
        for (t.map.keys(), t.map.values()) |key, rec| {
            const original = try cleanSeps(a, rec.path);
            var ancestor = original;
            var dest = moves.get(key);
            while (ancestor.len > 0 and dest == null) {
                ancestor = if (std.mem.findScalarLast(u8, ancestor, '\\')) |i| ancestor[0..i] else "";
                dest = moves.get(try normalizeKey(a, ancestor));
            }
            const d = dest orelse continue;
            const path = try std.mem.concat(a, u8, &.{ try cleanSeps(a, d), original[ancestor.len..] });
            const new_key = try normalizeKey(a, path);
            if (std.mem.eql(u8, new_key, key) and std.mem.eql(u8, path, rec.path)) continue;
            try relocated.append(a, .{ .old_key = try a.dupe(u8, key), .path = path, .tags = rec.tags });
        }
        if (relocated.items.len == 0) return;
        for (relocated.items) |m| if (t.map.fetchOrderedRemove(m.old_key)) |kv| {
            gpa.free(kv.key);
            gpa.free(kv.value.path);
        };
        for (relocated.items) |m| try t.put(m.path, m.tags);
        t.changed();
    }

    fn cleanSeps(a: Allocator, p: []const u8) ![]const u8 {
        const out = try a.dupe(u8, p);
        std.mem.replaceScalar(u8, out, '/', '\\');
        return std.mem.trimEnd(u8, out, "\\");
    }

    /// Paths tagged `c` (borrowed from the store).
    pub fn pathsForColor(t: *const Tags, gpa: Allocator, c: Color) ![][]const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        errdefer out.deinit(gpa);
        for (t.map.values()) |*r| if (r.tags.has(c)) try out.append(gpa, r.path);
        return out.toOwnedSlice(gpa);
    }

    pub fn counts(t: *const Tags) std.EnumArray(Color, usize) {
        var out: std.EnumArray(Color, usize) = .initFill(0);
        for (t.map.values()) |*r| for (r.tags.slice()) |c| {
            out.getPtr(c).* += 1;
        };
        return out;
    }

    pub fn save(t: *const Tags, gpa: Allocator) ![]u8 {
        var o: persist.Out = undefined;
        o.init(gpa);
        defer o.deinit();
        try o.w.beginObject();
        for (t.map.keys(), t.map.values()) |k, *r| {
            try o.w.objectField(k);
            try o.w.beginObject();
            try o.kv("path", r.path);
            try o.w.objectField("tags");
            try o.w.beginArray();
            for (r.tags.slice()) |c| try o.w.write(@tagName(c));
            try o.w.endArray();
            try o.w.endObject();
        }
        try o.w.endObject();
        return o.finish();
    }

    /// Replaces the tags with saved text (invalid records dropped).
    pub fn load(t: *Tags, text: []const u8) !void {
        var arena: std.heap.ArenaAllocator = .init(t.gpa);
        defer arena.deinit();
        const root = persist.parse(arena.allocator(), text) orelse return;
        if (root != .object) return;
        t.clear();
        var it = root.object.iterator();
        while (it.next()) |kv| {
            const path = persist.asStr(persist.field(kv.value_ptr.*, "path")) orelse continue;
            const list = persist.asArray(persist.field(kv.value_ptr.*, "tags")) orelse continue;
            var s: Set = .{};
            for (list) |v| if (persist.asEnum(Color, v)) |c| s.add(c);
            if (s.len == 0) continue;
            const key = try t.gpa.dupe(u8, kv.key_ptr.*);
            errdefer t.gpa.free(key);
            const p = try t.gpa.dupe(u8, path);
            errdefer t.gpa.free(p);
            const gop = try t.map.getOrPut(t.gpa, key);
            if (gop.found_existing) {
                t.gpa.free(key);
                t.gpa.free(gop.value_ptr.path);
            }
            gop.value_ptr.* = .{ .path = p, .tags = s };
        }
        t.version +%= 1;
        t.dirty = false;
    }
};

test {
    _ = @import("tags_test.zig");
}
