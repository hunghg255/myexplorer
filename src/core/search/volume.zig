//! Compact in-memory index of one volume or folder root (Rust `volume.rs`),
//! sized for 2-5M entries in the low hundreds of MB:
//! - every name lives in one UTF-8 arena (no per-entry allocation);
//! - a `FileRecord` is 12 bytes (name offset, 48-bit parent FRN, 12-bit
//!   name length + flags); paths are rebuilt from `dirs` only for hits;
//! - FRN -> entry lookup is a sorted 10-byte `FrnEntry` table plus a small
//!   delta map for live inserts;
//! - pinyin initials sit in a sparse side table for CJK names only.
//! Path building and ranking: volume_paths.zig.
const std = @import("std");
const pinyin = @import("pinyin.zig");
const lower = @import("lower.zig");
const Allocator = std.mem.Allocator;

/// 48-bit NTFS file reference number (the 16-bit sequence stripped).
pub const frn_mask: u64 = 0x0000_FFFF_FFFF_FFFF;
/// The NTFS root directory record; synthetic indexes use it as their root too.
pub const root_frn: u64 = 5;

pub const name_len_mask: u16 = 0x0FFF;
pub const flag_dir: u16 = 1 << 12;
pub const flag_deleted: u16 = 1 << 13;
pub const flag_pinyin: u16 = 1 << 14;

pub const FileRecord = extern struct {
    name_off: u32,
    parent_lo: u32,
    parent_hi: u16,
    len_flags: u16,

    pub fn init(parent: u64, name_off: u32, name_len: u16, flags: u16) FileRecord {
        const p = parent & frn_mask;
        return .{ .name_off = name_off, .parent_lo = @truncate(p), .parent_hi = @truncate(p >> 32), .len_flags = (name_len & name_len_mask) | (flags & ~name_len_mask) };
    }
    pub fn parentFrn(r: FileRecord) u64 {
        return @as(u64, r.parent_lo) | (@as(u64, r.parent_hi) << 32);
    }
    pub fn nameLen(r: FileRecord) u16 {
        return r.len_flags & name_len_mask;
    }
    pub fn isDir(r: FileRecord) bool {
        return r.len_flags & flag_dir != 0;
    }
    pub fn isDeleted(r: FileRecord) bool {
        return r.len_flags & flag_deleted != 0;
    }
    pub fn hasPinyin(r: FileRecord) bool {
        return r.len_flags & flag_pinyin != 0;
    }
};

pub const DirNode = extern struct {
    name_off: u32,
    parent_lo: u32,
    parent_hi: u16,
    name_len: u16,

    pub fn init(parent: u64, name_off: u32, name_len: u16) DirNode {
        const p = parent & frn_mask;
        return .{ .name_off = name_off, .parent_lo = @truncate(p), .parent_hi = @truncate(p >> 32), .name_len = name_len };
    }
    pub fn parentFrn(d: DirNode) u64 {
        return @as(u64, d.parent_lo) | (@as(u64, d.parent_hi) << 32);
    }
};

/// (48-bit FRN, u32 entry index) without padding.
pub const FrnEntry = extern struct {
    bytes: [10]u8,

    pub fn init(ref: u64, index: u32) FrnEntry {
        var e: FrnEntry = undefined;
        std.mem.writeInt(u48, e.bytes[0..6], @truncate(ref & frn_mask), .little);
        std.mem.writeInt(u32, e.bytes[6..10], index, .little);
        return e;
    }
    pub fn frn(e: FrnEntry) u64 {
        return std.mem.readInt(u48, e.bytes[0..6], .little);
    }
    pub fn idx(e: FrnEntry) u32 {
        return std.mem.readInt(u32, e.bytes[6..10], .little);
    }
};

comptime {
    std.debug.assert(@sizeOf(FileRecord) == 12);
    std.debug.assert(@sizeOf(DirNode) == 12);
    std.debug.assert(@sizeOf(FrnEntry) == 10);
}

const Span = struct { off: u32, len: u32 };

pub const VolumeIndex = struct {
    gpa: Allocator,
    /// "C:\" for drives, else the folder without a trailing separator.
    root: []u8,
    /// Lowercase root ending in a separator, for folder filters.
    root_lower_prefix: []u8,
    /// Path separator of this root: '\\' on Windows paths, else the native one.
    sep: u8,
    names: std.ArrayList(u8) = .empty,
    dirs: std.AutoHashMapUnmanaged(u64, DirNode) = .empty,
    entries: std.ArrayList(FileRecord) = .empty,
    frn_sorted: std.ArrayList(FrnEntry) = .empty,
    frn_delta: std.AutoHashMapUnmanaged(u64, u32) = .empty,
    pinyin_map: std.AutoHashMapUnmanaged(u32, Span) = .empty,
    pinyin_arena: std.ArrayList(u8) = .empty,
    live_count: u32 = 0,
    /// USN journal of an NTFS volume (0: none).
    journal_id: u64 = 0,
    next_usn: i64 = 0,

    pub fn init(gpa: Allocator, root_in: []const u8) Allocator.Error!VolumeIndex {
        const trimmed = std.mem.trimEnd(u8, root_in, "\\/");
        const drive = trimmed.len == 2 and trimmed[1] == ':';
        const root = if (drive) try std.mem.concat(gpa, u8, &.{ trimmed, "\\" }) else if (trimmed.len == 0) try gpa.dupe(u8, root_in[0..@min(root_in.len, 1)]) else try gpa.dupe(u8, trimmed);
        errdefer gpa.free(root);
        var prefix: std.ArrayList(u8) = .empty;
        errdefer prefix.deinit(gpa);
        try lower.appendLower(gpa, &prefix, root);
        const sep: u8 = if (drive or std.mem.indexOfScalar(u8, root, '\\') != null) '\\' else std.fs.path.sep;
        if (prefix.items.len == 0 or (prefix.items[prefix.items.len - 1] != '\\' and prefix.items[prefix.items.len - 1] != '/')) try prefix.append(gpa, sep);
        return .{ .gpa = gpa, .root = root, .root_lower_prefix = try prefix.toOwnedSlice(gpa), .sep = sep };
    }

    pub fn deinit(v: *VolumeIndex) void {
        const gpa = v.gpa;
        gpa.free(v.root);
        gpa.free(v.root_lower_prefix);
        v.names.deinit(gpa);
        v.dirs.deinit(gpa);
        v.entries.deinit(gpa);
        v.frn_sorted.deinit(gpa);
        v.frn_delta.deinit(gpa);
        v.pinyin_map.deinit(gpa);
        v.pinyin_arena.deinit(gpa);
        v.* = undefined;
    }

    pub fn sliceName(v: *const VolumeIndex, off: u32, len: u16) []const u8 {
        const end = @as(usize, off) + len;
        return if (end <= v.names.items.len) v.names.items[off..end] else "";
    }

    pub fn recordName(v: *const VolumeIndex, rec: FileRecord) []const u8 {
        return v.sliceName(rec.name_off, rec.nameLen());
    }

    /// Precomputed pinyin initials of entry `idx`, when its name has CJK.
    pub fn recordPinyin(v: *const VolumeIndex, idx: usize, rec: FileRecord) ?[]const u8 {
        if (!rec.hasPinyin()) return null;
        const s = v.pinyin_map.get(@intCast(idx)) orelse return null;
        return v.pinyin_arena.items[s.off..][0..s.len];
    }

    fn pushName(v: *VolumeIndex, name: []const u8) Allocator.Error!?struct { u32, u16 } {
        if (name.len > name_len_mask or v.names.items.len > std.math.maxInt(u32) - name.len) return null;
        const off: u32 = @intCast(v.names.items.len);
        try v.names.appendSlice(v.gpa, name);
        return .{ off, @intCast(name.len) };
    }

    fn setPinyin(v: *VolumeIndex, idx: u32, name: []const u8) Allocator.Error!bool {
        if (!pinyin.hasCjk(name)) {
            _ = v.pinyin_map.remove(idx);
            return false;
        }
        var buf: [4096]u8 = undefined;
        var fba: std.heap.FixedBufferAllocator = .init(&buf);
        const py = (pinyin.initials(fba.allocator(), name) catch null) orelse {
            _ = v.pinyin_map.remove(idx);
            return false;
        };
        const off: u32 = @intCast(v.pinyin_arena.items.len);
        try v.pinyin_arena.appendSlice(v.gpa, py);
        try v.pinyin_map.put(v.gpa, idx, .{ .off = off, .len = @intCast(py.len) });
        return true;
    }

    pub fn lookupFrn(v: *const VolumeIndex, frn: u64) ?u32 {
        const m = frn & frn_mask;
        if (v.frn_delta.get(m)) |i| return i;
        const items = v.frn_sorted.items;
        var lo: usize = 0;
        var hi: usize = items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const f = items[mid].frn();
            if (f == m) return items[mid].idx();
            if (f < m) lo = mid + 1 else hi = mid;
        }
        return null;
    }

    /// Appends during the initial scan; call `finalizeScan` once at the end.
    pub fn pushBulk(v: *VolumeIndex, frn: u64, parent: u64, name: []const u8, is_dir: bool) Allocator.Error!void {
        const nm = (try v.pushName(name)) orelse return;
        if (v.entries.items.len >= std.math.maxInt(u32)) return;
        const idx: u32 = @intCast(v.entries.items.len);
        const m = frn & frn_mask;
        var flags: u16 = if (is_dir) flag_dir else 0;
        if (try v.setPinyin(idx, name)) flags |= flag_pinyin;
        try v.entries.append(v.gpa, .init(parent, nm[0], nm[1], flags));
        try v.frn_sorted.append(v.gpa, .init(m, idx));
        v.live_count +|= 1;
        if (is_dir) try v.dirs.put(v.gpa, m, .init(parent, nm[0], nm[1]));
    }

    fn frnLess(_: void, a: FrnEntry, b: FrnEntry) bool {
        return a.frn() < b.frn();
    }

    /// Sorts the FRN table (when needed) and releases spare capacity.
    pub fn finalizeScan(v: *VolumeIndex) void {
        const items = v.frn_sorted.items;
        var sorted = true;
        var i: usize = 1;
        while (i < items.len) : (i += 1) if (items[i - 1].frn() > items[i].frn()) {
            sorted = false;
            break;
        };
        if (!sorted) std.sort.pdq(FrnEntry, items, {}, frnLess);
        v.shrinkToFit();
    }

    pub fn shrinkToFit(v: *VolumeIndex) void {
        v.names.shrinkAndFree(v.gpa, v.names.items.len);
        v.entries.shrinkAndFree(v.gpa, v.entries.items.len);
        v.frn_sorted.shrinkAndFree(v.gpa, v.frn_sorted.items.len);
        v.pinyin_arena.shrinkAndFree(v.gpa, v.pinyin_arena.items.len);
    }

    /// Inserts or updates by FRN (USN creates and renames, watcher adds).
    pub fn upsert(v: *VolumeIndex, frn: u64, parent: u64, name: []const u8, is_dir: bool) Allocator.Error!void {
        const m = frn & frn_mask;
        if (v.lookupFrn(m)) |idx| if (idx < v.entries.items.len) {
            const existing = v.entries.items[idx];
            const nm: struct { u32, u16 } = if (std.mem.eql(u8, v.recordName(existing), name))
                .{ existing.name_off, existing.nameLen() }
            else
                (try v.pushName(name)) orelse return;
            if (existing.isDeleted()) v.live_count +|= 1;
            var flags: u16 = if (is_dir) flag_dir else 0;
            if (try v.setPinyin(idx, name)) flags |= flag_pinyin;
            v.entries.items[idx] = .init(parent, nm[0], nm[1], flags);
            if (is_dir) {
                try v.dirs.put(v.gpa, m, .init(parent, nm[0], nm[1]));
            } else if (existing.isDir()) _ = v.dirs.remove(m);
            return;
        };
        const nm = (try v.pushName(name)) orelse return;
        if (v.entries.items.len >= std.math.maxInt(u32)) return;
        const idx: u32 = @intCast(v.entries.items.len);
        var flags: u16 = if (is_dir) flag_dir else 0;
        if (try v.setPinyin(idx, name)) flags |= flag_pinyin;
        try v.entries.append(v.gpa, .init(parent, nm[0], nm[1], flags));
        try v.frn_delta.put(v.gpa, m, idx);
        v.live_count +|= 1;
        if (is_dir) try v.dirs.put(v.gpa, m, .init(parent, nm[0], nm[1]));
    }

    /// Marks an entry deleted by FRN (a tombstone; its slot stays).
    pub fn remove(v: *VolumeIndex, frn: u64) void {
        const m = frn & frn_mask;
        _ = v.dirs.remove(m);
        const idx = v.lookupFrn(m) orelse return;
        if (idx >= v.entries.items.len) return;
        const slot = &v.entries.items[idx];
        if (!slot.isDeleted()) {
            slot.len_flags |= flag_deleted;
            v.live_count -|= 1;
        }
        if (slot.hasPinyin()) {
            slot.len_flags &= ~flag_pinyin;
            _ = v.pinyin_map.remove(idx);
        }
    }
};

const testing = std.testing;

test "volume records stay compact and tombstone on delete" {
    var vol = try VolumeIndex.init(testing.allocator, "F:\\");
    defer vol.deinit();
    try testing.expectEqualStrings("F:\\", vol.root);
    try testing.expectEqualStrings("f:\\", vol.root_lower_prefix);
    try vol.pushBulk(101, 100, "nsh-file-explorer", true);
    try vol.pushBulk(100, root_frn, "repos", true);
    try vol.pushBulk(102, 101, "App.tsx", false);
    try vol.pushBulk(104, 101, "展会模型.stl", false);
    vol.finalizeScan();
    try testing.expectEqual(@as(u32, 4), vol.live_count);
    try testing.expectEqual(@as(?u32, 2), vol.lookupFrn(102));
    try testing.expectEqualStrings("zhmxstl", vol.recordPinyin(3, vol.entries.items[3]).?);
    try vol.upsert(102, 101, "Main.tsx", false);
    try testing.expectEqual(@as(u32, 4), vol.live_count);
    try testing.expectEqualStrings("Main.tsx", vol.recordName(vol.entries.items[2]));
    try vol.upsert(103, 101, "NewFile.rs", false);
    try testing.expectEqual(@as(u32, 5), vol.live_count);
    vol.remove(102);
    vol.remove(103);
    vol.remove(104);
    try testing.expect(vol.entries.items[2].isDeleted() and vol.entries.items[4].isDeleted());
    try testing.expectEqual(@as(?[]const u8, null), vol.recordPinyin(3, vol.entries.items[3]));
    try testing.expectEqual(@as(u32, 2), vol.live_count);
    // Re-creating a deleted FRN revives its slot.
    try vol.upsert(102, 101, "Main.tsx", false);
    try testing.expectEqual(@as(u32, 3), vol.live_count);
}

test "volume root normalisation" {
    var a = try VolumeIndex.init(testing.allocator, "C:");
    defer a.deinit();
    try testing.expectEqualStrings("C:\\", a.root);
    var b = try VolumeIndex.init(testing.allocator, "D:\\Users\\Me\\");
    defer b.deinit();
    try testing.expectEqualStrings("D:\\Users\\Me", b.root);
    try testing.expectEqualStrings("d:\\users\\me\\", b.root_lower_prefix);
    var c = try VolumeIndex.init(testing.allocator, "/tmp/x/");
    defer c.deinit();
    try testing.expectEqualStrings("/tmp/x", c.root);
    // A root without '\\' takes the native separator.
    try testing.expectEqualStrings("/tmp/x" ++ std.fs.path.sep_str, c.root_lower_prefix);
}
