//! The compact scan tree (VeloFiles' DiskArena): flat nodes, a name pool,
//! per-directory metadata and one CSR `children` array. Built by scanner
//! workers (under one lock) through `addNode`, then `finalize`d once.
const std = @import("std");
const builtin = @import("builtin");
const types = @import("types.zig");

const Allocator = std.mem.Allocator;
const is_windows = builtin.os.tag == .windows;
pub const sep: u8 = if (is_windows) '\\' else '/';
pub const none: u32 = std.math.maxInt(u32);
const cc = types.category_count;

pub const Node = struct {
    parent: u32,
    name_off: u32,
    name_len: u32,
    /// Index into `dirs`, `none` for files.
    dir_idx: u32,
    size: u64,
    modified_secs: u64,
    cat_idx: u8,
    removed: bool,
};

pub const DirMeta = struct {
    file_count: u64 = 0,
    dir_count: u64 = 0,
    direct_files: u32 = 0,
    max_direct_files: u32 = 0,
    max_file_size: u64 = 0,
    cat_bytes: [cc]u64 = @splat(0),
    cat_counts: [cc]u64 = @splat(0),
    children_start: u32 = 0,
    children_len: u32 = 0,
};

fn isSep(c: u8) bool {
    return c == '/' or c == '\\';
}

/// Cleans a root path: trims, native separators on Windows, no trailing
/// separator (except a root such as `C:\` or `/`). The result is owned by the caller.
pub fn cleanRoot(gpa: Allocator, root: []const u8) ![]u8 {
    const s = std.mem.trim(u8, root, " \t\r\n");
    if (s.len == 0) return gpa.alloc(u8, 0);
    const out = try gpa.dupe(u8, s);
    errdefer gpa.free(out);
    if (is_windows) for (out) |*c| if (c.* == '/') {
        c.* = '\\';
    };
    var len = out.len;
    const min_len: usize = if (is_windows) 3 else 1;
    while (len > min_len and isSep(out[len - 1])) len -= 1;
    if (is_windows and len == 2 and out[1] == ':') {
        // "C:" -> "C:\"
        const grown = try gpa.alloc(u8, 3);
        @memcpy(grown[0..2], out[0..2]);
        grown[2] = '\\';
        gpa.free(out);
        return grown;
    }
    return gpa.realloc(out, len);
}

/// The last component of `path`, or the trimmed path for roots.
pub fn displayName(path: []const u8) []const u8 {
    const trimmed = std.mem.trimEnd(u8, path, "\\/");
    if (trimmed.len == 0) return path;
    var i = trimmed.len;
    while (i > 0 and !isSep(trimmed[i - 1])) i -= 1;
    const base = trimmed[i..];
    if (base.len == 0 or (is_windows and base.len == 2 and base[1] == ':')) return trimmed;
    return base;
}

pub fn segmentMatches(a: []const u8, b: []const u8) bool {
    return if (is_windows) std.ascii.eqlIgnoreCase(a, b) else std.mem.eql(u8, a, b);
}

pub const Arena = struct {
    gpa: Allocator,
    root_path: []u8,
    names: std.ArrayList(u8) = .empty,
    nodes: std.ArrayList(Node) = .empty,
    dirs: std.ArrayList(DirMeta) = .empty,
    children: std.ArrayList(u32) = .empty,

    pub fn init(gpa: Allocator, root_path: []const u8) !Arena {
        const clean = try cleanRoot(gpa, root_path);
        var a: Arena = .{ .gpa = gpa, .root_path = clean };
        errdefer a.deinit();
        const label = displayName(clean);
        try a.names.appendSlice(gpa, label);
        try a.nodes.append(gpa, .{
            .parent = none,
            .name_off = 0,
            .name_len = @intCast(label.len),
            .dir_idx = 0,
            .size = 0,
            .modified_secs = 0,
            .cat_idx = types.folder_cat_idx,
            .removed = false,
        });
        try a.dirs.append(gpa, .{});
        return a;
    }

    pub fn deinit(a: *Arena) void {
        a.gpa.free(a.root_path);
        a.names.deinit(a.gpa);
        a.nodes.deinit(a.gpa);
        a.dirs.deinit(a.gpa);
        a.children.deinit(a.gpa);
        a.* = undefined;
    }

    /// Heap bytes held (for memory reporting).
    pub fn memoryBytes(a: *const Arena) usize {
        return a.names.capacity + a.nodes.capacity * @sizeOf(Node) + a.dirs.capacity * @sizeOf(DirMeta) +
            a.children.capacity * 4 + a.root_path.len;
    }

    pub fn nodeName(a: *const Arena, id: usize) []const u8 {
        const n = a.nodes.items[id];
        return a.names.items[n.name_off..][0..n.name_len];
    }

    pub fn isDir(a: *const Arena, id: usize) bool {
        return a.nodes.items[id].dir_idx != none;
    }

    pub fn category(a: *const Arena, id: usize) types.Category {
        return @enumFromInt(a.nodes.items[id].cat_idx);
    }

    pub fn fileCount(a: *const Arena, id: usize) u64 {
        const n = a.nodes.items[id];
        if (n.dir_idx == none) return if (n.removed) 0 else 1;
        return a.dirs.items[n.dir_idx].file_count;
    }

    pub fn dirCount(a: *const Arena, id: usize) u64 {
        const d = a.nodes.items[id].dir_idx;
        return if (d == none) 0 else a.dirs.items[d].dir_count;
    }

    pub fn maxFileSize(a: *const Arena, id: usize) u64 {
        const n = a.nodes.items[id];
        return if (n.dir_idx == none) n.size else a.dirs.items[n.dir_idx].max_file_size;
    }

    pub fn weight(a: *const Arena, id: usize, metric: types.Metric) u64 {
        return switch (metric) {
            .files => a.fileCount(id),
            .size => a.nodes.items[id].size,
        };
    }

    pub fn dirChildren(a: *const Arena, dir_idx: usize) []const u32 {
        const m = a.dirs.items[dir_idx];
        const end = @as(usize, m.children_start) + m.children_len;
        if (end > a.children.items.len) return &.{};
        return a.children.items[m.children_start..end];
    }

    /// Children of node `id` (empty for files).
    pub fn childrenOf(a: *const Arena, id: usize) []const u32 {
        const d = a.nodes.items[id].dir_idx;
        return if (d == none) &.{} else a.dirChildren(d);
    }

    /// The full path of node `id`, allocated in `out`.
    pub fn nodePath(a: *const Arena, out: Allocator, id: usize) ![]u8 {
        if (id == 0) return out.dupe(u8, a.root_path);
        var chain: std.ArrayList(u32) = .empty;
        defer chain.deinit(a.gpa);
        var cur = id;
        while (cur != 0 and cur < a.nodes.items.len) {
            try chain.append(a.gpa, @intCast(cur));
            const p = a.nodes.items[cur].parent;
            if (p == none) break;
            cur = p;
        }
        var buf: std.ArrayList(u8) = .empty;
        errdefer buf.deinit(out);
        try buf.appendSlice(out, a.root_path);
        var i = chain.items.len;
        while (i > 0) {
            i -= 1;
            if (buf.items.len > 0 and !isSep(buf.items[buf.items.len - 1])) try buf.append(out, sep);
            try buf.appendSlice(out, a.nodeName(chain.items[i]));
        }
        return buf.toOwnedSlice(out);
    }

    /// The node at `target` (a path inside the scan), null when absent. An
    /// empty path or the root is node 0. Removed nodes are not found.
    pub fn findNode(a: *const Arena, target: []const u8) ?usize {
        const t = std.mem.trim(u8, target, " \t\r\n");
        if (t.len == 0 or a.root_path.len == 0) return 0;
        var cleaned_buf: [std.fs.max_path_bytes]u8 = undefined;
        if (t.len > cleaned_buf.len) return null;
        @memcpy(cleaned_buf[0..t.len], t);
        var len = t.len;
        if (is_windows) for (cleaned_buf[0..len]) |*c| if (c.* == '/') {
            c.* = '\\';
        };
        const min_len: usize = if (is_windows) 3 else 1;
        while (len > min_len and isSep(cleaned_buf[len - 1])) len -= 1;
        const cleaned = cleaned_buf[0..len];
        if (segmentMatches(cleaned, a.root_path)) return 0;
        const root_len = a.root_path.len;
        if (cleaned.len <= root_len) return null;
        if (!segmentMatches(cleaned[0..root_len], a.root_path)) return null;
        const rest = if (isSep(a.root_path[root_len - 1]))
            cleaned[root_len..]
        else if (isSep(cleaned[root_len]))
            cleaned[root_len + 1 ..]
        else
            return null;
        var cur: usize = 0;
        var it = std.mem.tokenizeAny(u8, rest, "\\/");
        while (it.next()) |seg| {
            if (a.nodes.items[cur].dir_idx == none) return null;
            var found: ?usize = null;
            for (a.childrenOf(cur)) |cid| {
                if (!a.nodes.items[cid].removed and segmentMatches(a.nodeName(cid), seg)) {
                    found = cid;
                    break;
                }
            }
            cur = found orelse return null;
        }
        return cur;
    }

    /// Adds a child of directory node `parent_id`; returns its id.
    pub fn addNode(a: *Arena, parent_id: usize, name: []const u8, is_dir: bool, own_size: u64, cat: types.Category, modified_secs: u64) !usize {
        const id = a.nodes.items.len;
        const name_off: u32 = @intCast(a.names.items.len);
        try a.names.appendSlice(a.gpa, name);
        var dir_idx: u32 = none;
        if (is_dir) {
            dir_idx = @intCast(a.dirs.items.len);
            try a.dirs.append(a.gpa, .{});
        }
        try a.nodes.append(a.gpa, .{
            .parent = @intCast(parent_id),
            .name_off = name_off,
            .name_len = @intCast(name.len),
            .dir_idx = dir_idx,
            .size = if (is_dir) 0 else own_size,
            .modified_secs = modified_secs,
            .cat_idx = if (is_dir) types.folder_cat_idx else @intFromEnum(cat),
            .removed = false,
        });
        const pd = a.nodes.items[parent_id].dir_idx;
        if (pd != none) a.dirs.items[pd].children_len +|= 1;
        return id;
    }

    pub fn lessBySize(a: *const Arena, x: u32, y: u32) bool {
        const nx = a.nodes.items[x];
        const ny = a.nodes.items[y];
        if (nx.size != ny.size) return nx.size > ny.size;
        return std.mem.order(u8, a.nodeName(x), a.nodeName(y)) == .lt;
    }

    /// Builds the CSR child slices, aggregates bottom-up, sorts every
    /// directory's children largest first and trims the buffers.
    pub fn finalize(a: *Arena) !void {
        const gpa = a.gpa;
        var cursor: u32 = 0;
        for (a.dirs.items) |*d| {
            d.children_start = cursor;
            cursor +|= d.children_len;
        }
        try a.children.resize(gpa, cursor);
        @memset(a.children.items, 0);
        const fill = try gpa.alloc(u32, a.dirs.items.len);
        defer gpa.free(fill);
        for (a.dirs.items, fill) |d, *f| f.* = d.children_start;
        for (1..a.nodes.items.len) |id| {
            const pd = a.nodes.items[a.nodes.items[id].parent].dir_idx;
            if (pd == none) continue;
            a.children.items[fill[pd]] = @intCast(id);
            fill[pd] += 1;
        }

        // Breadth-first directory order, aggregated in reverse.
        var order: std.ArrayList(u32) = .empty;
        defer order.deinit(gpa);
        try order.append(gpa, 0);
        var head: usize = 0;
        while (head < order.items.len) : (head += 1) {
            for (a.childrenOf(order.items[head])) |cid| {
                if (a.isDir(cid)) try order.append(gpa, cid);
            }
        }
        var k = order.items.len;
        while (k > 0) {
            k -= 1;
            a.aggregate(order.items[k]);
        }

        for (a.dirs.items) |d| {
            if (d.children_len <= 1) continue;
            std.mem.sort(u32, a.children.items[d.children_start..][0..d.children_len], a, lessBySize);
        }
        a.nodes.shrinkAndFree(gpa, a.nodes.items.len);
        a.names.shrinkAndFree(gpa, a.names.items.len);
        a.dirs.shrinkAndFree(gpa, a.dirs.items.len);
        a.children.shrinkAndFree(gpa, a.children.items.len);
    }

    /// Recomputes directory `id`'s totals from its (live) children, which
    /// must be aggregated already.
    pub fn aggregate(a: *Arena, id: usize) void {
        const d_idx = a.nodes.items[id].dir_idx;
        var m: DirMeta = .{ .children_start = a.dirs.items[d_idx].children_start, .children_len = a.dirs.items[d_idx].children_len };
        var sum_bytes: u64 = 0;
        var max_child_direct: u32 = 0;
        var max_mtime = a.nodes.items[id].modified_secs;
        for (a.dirChildren(d_idx)) |cid| {
            const c = a.nodes.items[cid];
            if (c.removed) continue;
            sum_bytes +|= c.size;
            max_mtime = @max(max_mtime, c.modified_secs);
            if (c.dir_idx != none) {
                const cd = a.dirs.items[c.dir_idx];
                m.file_count +|= cd.file_count;
                m.dir_count +|= cd.dir_count + 1;
                max_child_direct = @max(max_child_direct, cd.max_direct_files);
                m.max_file_size = @max(m.max_file_size, cd.max_file_size);
                for (0..cc) |i| {
                    m.cat_bytes[i] +|= cd.cat_bytes[i];
                    m.cat_counts[i] +|= cd.cat_counts[i];
                }
            } else {
                m.file_count +|= 1;
                m.direct_files +|= 1;
                m.max_file_size = @max(m.max_file_size, c.size);
                if (c.cat_idx < cc) {
                    m.cat_bytes[c.cat_idx] +|= c.size;
                    m.cat_counts[c.cat_idx] +|= 1;
                }
            }
        }
        m.max_direct_files = @max(m.direct_files, max_child_direct);
        a.nodes.items[id].size = sum_bytes;
        a.nodes.items[id].modified_secs = max_mtime;
        a.dirs.items[d_idx] = m;
    }
};
