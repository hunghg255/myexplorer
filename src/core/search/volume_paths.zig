//! Paths of a `VolumeIndex` (Rust `volume.rs`): rebuilding a hit's path
//! from its parent FRN chain, ranking paths, and the synthetic FRNs that
//! let non-NTFS drives (ReFS, exFAT, FAT32) apply watcher changes by path.
const std = @import("std");
const volume = @import("volume.zig");
const lower = @import("lower.zig");
const Allocator = std.mem.Allocator;
const VolumeIndex = volume.VolumeIndex;
const FileRecord = volume.FileRecord;

/// A deterministic 48-bit FRN for `(parent, lowercase name)`, above the root.
pub fn stableFrn(parent: u64, name: []const u8) u64 {
    var h: u64 = 0xcbf2_9ce4_8422_2325 ^ (parent *% 0x9e37_79b9_7f4a_7c15);
    for (name) |b| {
        h ^= std.ascii.toLower(b);
        h *%= 0x0000_0100_0000_01b3;
    }
    const m = h & volume.frn_mask;
    return if (m <= volume.root_frn) m + 1024 else m;
}

pub const Paths = struct {
    /// The full path; the parent directory is `full[0..parent_len]`.
    full: []u8,
    parent_len: usize,

    pub fn parent(p: Paths) []const u8 {
        return p.full[0..p.parent_len];
    }
};

fn isDriveRoot(base: []const u8) bool {
    return base.len == 2 and base[1] == ':';
}

/// The path of `rec`, or null for orphans and entries under `$Recycle.Bin`,
/// `System Volume Information` or NTFS metadata folders.
pub fn resolve(v: *const VolumeIndex, gpa: Allocator, rec: FileRecord) Allocator.Error!?Paths {
    var chain: [64][]const u8 = undefined;
    var n: usize = 0;
    var cur = rec.parentFrn();
    while (cur != volume.root_frn) {
        if (n == chain.len) return null;
        const node = v.dirs.get(cur) orelse return null;
        const name = v.sliceName(node.name_off, node.name_len);
        const up = node.parentFrn();
        if (std.ascii.eqlIgnoreCase(name, "$Recycle.Bin") or std.ascii.eqlIgnoreCase(name, "System Volume Information") or
            (up == volume.root_frn and name.len > 0 and name[0] == '$')) return null;
        chain[n] = name;
        n += 1;
        if (up == cur) return null;
        cur = up;
    }
    const sep = v.sep;
    const base = std.mem.trimEnd(u8, v.root, &.{sep});
    const leaf = v.recordName(rec);
    var len = base.len + leaf.len + 2;
    for (chain[0..n]) |c| len += c.len + 1;
    var out: std.ArrayList(u8) = try .initCapacity(gpa, len);
    errdefer out.deinit(gpa);
    out.appendSliceAssumeCapacity(base);
    if (n == 0) {
        if (isDriveRoot(base) or base.len == 0) out.appendAssumeCapacity(sep);
    } else {
        var i = n;
        while (i > 0) {
            i -= 1;
            out.appendAssumeCapacity(sep);
            out.appendSliceAssumeCapacity(chain[i]);
        }
    }
    const parent_len = out.items.len;
    if (out.items.len == 0 or out.items[out.items.len - 1] != sep) out.appendAssumeCapacity(sep);
    out.appendSliceAssumeCapacity(leaf);
    return .{ .full = try out.toOwnedSlice(gpa), .parent_len = parent_len };
}

const deep_os = [_][]const u8{ "\\windows\\winsxs\\", "\\windows\\servicing\\", "\\windows\\assembly\\", "\\windows\\systemapps\\" };
const noisy = [_][]const u8{
    "\\node_modules\\",             "\\.git\\",          "\\.cache\\",              "\\appdata\\local\\temp\\",
    "\\appdata\\local\\packages\\", "\\target\\debug\\", "\\target\\release\\",     "\\build-ninja\\",
    "\\cmakefiles\\",               "\\program files\\", "\\program files (x86)\\", "\\perl\\lib\\",
};
const user_dirs = [_][]const u8{ "\\desktop\\", "\\documents\\", "\\downloads\\" };
const artifact_exts = [_][]const u8{ "dll", "sys", "mui", "cat", "winmd", "tlb", "rll", "obj", "o", "idx", "pdb", "ilk", "pyc", "lib", "exp" };

fn containsAny(hay: []const u8, needles: []const []const u8) bool {
    for (needles) |n| if (std.mem.indexOf(u8, hay, n) != null) return true;
    return false;
}

/// User files rank above OS caches, build output and runtime binaries;
/// shallower paths slightly above deeper ones. `/` counts as `\`.
pub fn rankAdjustment(full_path: []const u8) i32 {
    var buf: [2048]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&buf);
    // Paths over ~2 KB (rare) only get the depth term.
    const low = lower.lowerAlloc(fba.allocator(), full_path) catch return -@as(i32, @intCast(@min(std.mem.count(u8, full_path, "\\"), 16))) * 4;
    for (low) |*c| if (c.* == '/') {
        c.* = '\\';
    };
    var adj: i32 = 0;
    if (containsAny(low, &deep_os)) {
        adj -= 320;
    } else if (containsAny(low, &noisy)) {
        adj -= 140;
    } else if (containsAny(low, &user_dirs)) {
        adj += 45;
    }
    if (std.mem.lastIndexOfScalar(u8, low, '.')) |dot| {
        const ext = low[dot + 1 ..];
        for (artifact_exts) |e| if (std.mem.eql(u8, ext, e)) {
            adj -= 160;
            break;
        };
    }
    var depth: i32 = 0;
    for (low) |c| if (c == '\\') {
        depth += 1;
    };
    return adj - @min(depth, 16) * 4;
}

/// Adds `rel` ("repos\\app\\main.zig") to a synthetic-FRN volume, making
/// its missing folders.
pub fn upsertRelative(v: *VolumeIndex, rel: []const u8, is_dir: bool) Allocator.Error!void {
    var parts: [128][]const u8 = undefined;
    const n = split(rel, &parts);
    if (n == 0) return;
    var parent = volume.root_frn;
    for (parts[0 .. n - 1]) |dir| {
        const frn = stableFrn(parent, dir);
        if (!v.dirs.contains(frn)) try v.upsert(frn, parent, dir, true);
        parent = frn;
    }
    try v.upsert(stableFrn(parent, parts[n - 1]), parent, parts[n - 1], is_dir);
}

/// Removes `rel` from a synthetic-FRN volume.
pub fn removeRelative(v: *VolumeIndex, rel: []const u8) void {
    var parts: [128][]const u8 = undefined;
    const n = split(rel, &parts);
    if (n == 0) return;
    var parent = volume.root_frn;
    for (parts[0 .. n - 1]) |dir| parent = stableFrn(parent, dir);
    v.remove(stableFrn(parent, parts[n - 1]));
}

fn split(rel: []const u8, out: [][]const u8) usize {
    var n: usize = 0;
    var it = std.mem.tokenizeAny(u8, rel, "\\/");
    while (it.next()) |p| {
        if (n == out.len) return 0;
        out[n] = p;
        n += 1;
    }
    return n;
}

const testing = std.testing;

test "reconstructs volume paths (Rust vector)" {
    var vol = try VolumeIndex.init(testing.allocator, "F:\\");
    defer vol.deinit();
    try vol.pushBulk(101, 100, "nsh-file-explorer", true);
    try vol.pushBulk(100, volume.root_frn, "repos", true);
    try vol.pushBulk(102, 101, "App.tsx", false);
    try vol.pushBulk(103, volume.root_frn, "top.txt", false);
    try vol.pushBulk(104, 999, "orphan.txt", false);
    try vol.pushBulk(105, volume.root_frn, "$Recycle.Bin", true);
    try vol.pushBulk(106, 105, "gone.txt", false);
    vol.finalizeScan();
    const p = (try resolve(&vol, testing.allocator, vol.entries.items[2])).?;
    defer testing.allocator.free(p.full);
    try testing.expectEqualStrings("F:\\repos\\nsh-file-explorer\\App.tsx", p.full);
    try testing.expectEqualStrings("F:\\repos\\nsh-file-explorer", p.parent());
    const t = (try resolve(&vol, testing.allocator, vol.entries.items[3])).?;
    defer testing.allocator.free(t.full);
    try testing.expectEqualStrings("F:\\top.txt", t.full);
    try testing.expectEqualStrings("F:\\", t.parent());
    try testing.expect((try resolve(&vol, testing.allocator, vol.entries.items[4])) == null);
    try testing.expect((try resolve(&vol, testing.allocator, vol.entries.items[6])) == null);
}

test "relative path upserts and removes on synthetic volumes" {
    var vol = try VolumeIndex.init(testing.allocator, "E:\\");
    defer vol.deinit();
    try upsertRelative(&vol, "repos\\BambuStudio\\Plater.cpp", false);
    try testing.expectEqual(@as(u32, 3), vol.live_count);
    const last = vol.entries.items[vol.entries.items.len - 1];
    const p = (try resolve(&vol, testing.allocator, last)).?;
    defer testing.allocator.free(p.full);
    try testing.expectEqualStrings("E:\\repos\\BambuStudio\\Plater.cpp", p.full);
    removeRelative(&vol, "repos/BambuStudio/plater.cpp");
    try testing.expectEqual(@as(u32, 2), vol.live_count);
}

test "path rank adjustment" {
    try testing.expectEqual(@as(i32, 45 - 16), rankAdjustment("C:\\Users\\me\\Desktop\\a.txt"));
    try testing.expectEqual(@as(i32, -320 - 160 - 16), rankAdjustment("C:\\Windows\\WinSxS\\x\\a.dll"));
    try testing.expectEqual(@as(i32, -140 - 8), rankAdjustment("C:\\Program Files\\App.exe"));
}
