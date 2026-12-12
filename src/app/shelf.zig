//! The File Shelf (VeloFiles `shelf.ts`): files collected across folders to
//! copy or move together. Shared by all windows; open/closed per window.
//! Notices are returned (`AddResult`) for the caller to show.
const std = @import("std");
const types = @import("../core/fs/types.zig");
const paths = @import("paths.zig");
const str = @import("strings.zig");
const Allocator = std.mem.Allocator;

pub const drop_sentinel = "__shelf__";

pub const Item = struct { entry: types.FileEntry, parent: []const u8 };

pub const AddResult = union(enum) {
    /// Nothing addable (virtual or archive paths).
    none,
    /// Every path was already on the shelf (notice "already in shelf").
    already,
    /// Added one item (notice "added <name>").
    one: []const u8,
    /// Added n items.
    many: usize,
};

fn stageable(p: []const u8) bool {
    return p.len > 0 and !paths.isVirtualView(p) and !paths.isArchiveView(p);
}

/// Shelf key: lowercase, no trailing separators, `c:` → `c:\`.
fn keyEql(a: []const u8, b: []const u8) bool {
    const x = std.mem.trimEnd(u8, a, "\\/");
    const y = std.mem.trimEnd(u8, b, "\\/");
    return std.ascii.eqlIgnoreCase(x, y);
}

pub const Shelf = struct {
    gpa: Allocator,
    items: std.ArrayList(Item) = .empty,
    open_windows: std.ArrayList([]const u8) = .empty,
    version: u32 = 0,

    pub fn init(gpa: Allocator) Shelf {
        return .{ .gpa = gpa };
    }

    pub fn deinit(s: *Shelf) void {
        s.clear();
        s.items.deinit(s.gpa);
        str.freeList(s.gpa, &s.open_windows);
    }

    pub fn count(s: *const Shelf) usize {
        return s.items.items.len;
    }

    /// Bytes of the files (folders count 0).
    pub fn totalBytes(s: *const Shelf) u64 {
        var n: u64 = 0;
        for (s.items.items) |it| if (!it.entry.is_dir) {
            n += it.entry.size;
        };
        return n;
    }

    pub fn contains(s: *const Shelf, path: []const u8) bool {
        for (s.items.items) |it| if (keyEql(it.entry.path, path)) return true;
        return false;
    }

    fn windowIndex(s: *const Shelf, win: []const u8) ?usize {
        for (s.open_windows.items, 0..) |w, i| if (std.mem.eql(u8, w, win)) return i;
        return null;
    }

    pub fn isOpen(s: *const Shelf, win: []const u8) bool {
        return s.windowIndex(win) != null;
    }

    pub fn open(s: *Shelf, win: []const u8) !void {
        if (s.isOpen(win)) return;
        try s.open_windows.append(s.gpa, try s.gpa.dupe(u8, win));
        s.version +%= 1;
    }

    pub fn close(s: *Shelf, win: []const u8) void {
        const i = s.windowIndex(win) orelse return;
        s.gpa.free(s.open_windows.orderedRemove(i));
        s.version +%= 1;
    }

    pub fn toggle(s: *Shelf, win: []const u8) !void {
        if (s.isOpen(win)) s.close(win) else try s.open(win);
    }

    /// Window closed.
    pub const cleanupWindow = close;

    /// Adds entries not on the shelf yet and opens it in `win`.
    pub fn addEntries(s: *Shelf, entries: []const types.FileEntry, win: []const u8) !AddResult {
        var added: usize = 0;
        var any = false;
        for (entries) |e| {
            if (!stageable(e.path)) continue;
            any = true;
            if (s.contains(e.path)) continue;
            const entry = try str.cloneEntry(s.gpa, e);
            errdefer str.freeEntry(s.gpa, entry);
            const parent = try s.gpa.dupe(u8, paths.parentDir(e.path) orelse "");
            errdefer s.gpa.free(parent);
            try s.items.append(s.gpa, .{ .entry = entry, .parent = parent });
            added += 1;
        }
        if (!any) return .none;
        try s.open(win);
        if (added == 0) return .already;
        s.version +%= 1;
        return if (added == 1) .{ .one = s.items.items[s.items.items.len - 1].entry.name } else .{ .many = added };
    }

    /// The paths to stat before `addStatted` (stageable, not on the shelf). Caller frees the slice.
    pub fn missingPaths(s: *const Shelf, gpa: Allocator, path_list: []const []const u8) ![][]const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        errdefer out.deinit(gpa);
        for (path_list) |p| if (stageable(p) and !s.contains(p)) try out.append(gpa, p);
        return out.toOwnedSlice(gpa);
    }

    /// Adds dropped paths: stat results where found, else a plain file entry.
    pub fn addPaths(s: *Shelf, path_list: []const []const u8, stat: []const types.FileEntry, win: []const u8) !AddResult {
        var arena: std.heap.ArenaAllocator = .init(s.gpa);
        defer arena.deinit();
        var list: std.ArrayList(types.FileEntry) = .empty;
        var any = false;
        for (path_list) |p| {
            if (!stageable(p)) continue;
            any = true;
            if (s.contains(p)) continue;
            const found = for (stat) |e| {
                if (keyEql(e.path, p)) break e;
            } else blk: {
                const name = paths.folderTitle(p);
                const dot = std.mem.findScalarLast(u8, name, '.');
                const ext = if (dot) |d| (if (d > 0) try std.ascii.allocLowerString(arena.allocator(), name[d + 1 ..]) else "") else "";
                break :blk types.FileEntry{ .name = name, .path = p, .is_dir = false, .is_hidden = false, .size = 0, .modified_ms = 0, .extension = ext, .kind = .file };
            };
            try list.append(arena.allocator(), found);
        }
        if (!any) return .none;
        if (list.items.len == 0) {
            try s.open(win);
            return .already;
        }
        return s.addEntries(list.items, win);
    }

    pub fn remove(s: *Shelf, path: []const u8) void {
        var i: usize = 0;
        while (i < s.items.items.len) {
            if (keyEql(s.items.items[i].entry.path, path)) {
                freeItem(s.gpa, s.items.orderedRemove(i));
                s.version +%= 1;
            } else i += 1;
        }
    }

    pub fn clear(s: *Shelf) void {
        for (s.items.items) |it| freeItem(s.gpa, it);
        s.items.clearRetainingCapacity();
        s.version +%= 1;
    }

    fn freeItem(gpa: Allocator, it: Item) void {
        str.freeEntry(gpa, it.entry);
        gpa.free(it.parent);
    }

    /// The paths to transfer (borrowed). Caller frees the slice.
    pub fn transferPaths(s: *const Shelf, gpa: Allocator) ![][]const u8 {
        const out = try gpa.alloc([]const u8, s.items.items.len);
        for (s.items.items, out) |it, *o| o.* = it.entry.path;
        return out;
    }

    /// After "Move here": drops moved items; closes the shelf everywhere when empty.
    pub fn finishMove(s: *Shelf, completed: []const types.TransferPair) void {
        if (completed.len == 0) return;
        for (completed) |pr| s.remove(pr.from);
        if (s.items.items.len == 0) {
            for (s.open_windows.items) |w| s.gpa.free(w);
            s.open_windows.clearRetainingCapacity();
        }
        s.version +%= 1;
    }
};

/// Whether "Copy here"/"Move here" can target `dest` (a real folder).
pub fn canTransferTo(dest: []const u8) bool {
    return dest.len > 0 and !paths.isNonDirectoryPath(dest);
}

test {
    _ = @import("shelf_test.zig");
}
