//! Fixed drives, NTFS MFT enumeration and the USN journal (Rust `ntfs.rs`).
//! Raw volume access needs elevation (the service runs as LocalSystem).
//! Windows only: elsewhere `listFixedDrives` is empty and scans fail with
//! `error.Unsupported`.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const w = @import("../../platform/win32/usn.zig");
const volume = @import("volume.zig");
const walk = @import("walk.zig");
const VolumeIndex = volume.VolumeIndex;

const is_windows = builtin.os.tag == .windows;

pub const FixedDrive = struct {
    /// "C:\".
    root: [3]u8,
    is_ntfs: bool,

    pub fn rootSlice(d: *const FixedDrive) []const u8 {
        return &d.root;
    }
};

/// Whether `letter` is selected by `include` (empty: every drive; first char counts).
pub fn driveSelected(letter: u8, include: []const []const u8) bool {
    if (include.len == 0) return true;
    for (include) |d| {
        const t = std.mem.trim(u8, d, &std.ascii.whitespace);
        if (t.len > 0 and std.ascii.toUpper(t[0]) == std.ascii.toUpper(letter)) return true;
    }
    return false;
}

/// Local fixed drives (NTFS, ReFS, exFAT, FAT32) among `include`.
pub fn listFixedDrives(gpa: Allocator, include: []const []const u8) Allocator.Error![]FixedDrive {
    if (!is_windows) return &.{};
    var buf: [512]u16 = undefined;
    const len = w.GetLogicalDriveStringsW(buf.len, &buf);
    if (len == 0 or len > buf.len) return &.{};
    const old = w.SetErrorMode(w.SEM_FAILCRITICALERRORS);
    defer _ = w.SetErrorMode(old);
    var out: std.ArrayList(FixedDrive) = .empty;
    errdefer out.deinit(gpa);
    var it = std.mem.tokenizeScalar(u16, buf[0..len], 0);
    while (it.next()) |root| {
        if (root.len < 2 or root[0] > 0x7F or root[1] != ':') continue;
        const letter: u8 = std.ascii.toUpper(@intCast(root[0]));
        var root_z = [_:0]u16{ letter, ':', '\\' };
        if (w.GetDriveTypeW(&root_z) != w.DRIVE_FIXED) continue;
        if (!driveSelected(letter, include)) continue;
        var fs_name: [32]u16 = undefined;
        if (w.GetVolumeInformationW(&root_z, null, 0, null, null, null, &fs_name, fs_name.len) == 0) continue;
        const n = std.mem.indexOfScalar(u16, &fs_name, 0) orelse fs_name.len;
        const ntfs = std.unicode.wtf8ToWtf16LeStringLiteral("NTFS");
        const is_ntfs = n == 4 and for (fs_name[0..4], ntfs) |a, b| {
            if (std.ascii.toUpper(@truncate(a)) != b or a > 0x7F) break false;
        } else true;
        try out.append(gpa, .{ .root = .{ letter, ':', '\\' }, .is_ntfs = is_ntfs });
    }
    return out.toOwnedSlice(gpa);
}

pub const ScanError = error{ Unsupported, AccessDenied, OutOfMemory };

/// NTFS through the MFT, other file systems through a parallel walk.
pub fn scanFixedVolume(gpa: Allocator, io: Io, drive: FixedDrive, cancel: ?*const std.atomic.Value(bool)) ScanError!VolumeIndex {
    if (drive.is_ntfs) return scanNtfs(gpa, drive.root[0], cancel);
    return walk.scanTree(gpa, io, &drive.root, cancel);
}

fn openVolume(letter: u8) ?w.HANDLE {
    const dev = [_:0]u16{ '\\', '\\', '.', '\\', std.ascii.toUpper(letter), ':' };
    return w.handle(w.CreateFileW(&dev, w.GENERIC_READ, w.FILE_SHARE_ALL, null, w.OPEN_EXISTING, 0, null));
}

/// UTF-16 file name to UTF-8 in `out` (lone surrogates become U+FFFD, as Rust's lossy decode).
pub fn nameUtf8(units: []align(1) const u16, out: []u8) []const u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < units.len) {
        var cp: u21 = units[i];
        i += 1;
        if (cp >= 0xD800 and cp <= 0xDBFF and i < units.len and units[i] >= 0xDC00 and units[i] <= 0xDFFF) {
            cp = 0x10000 + ((cp - 0xD800) << 10) + (units[i] - 0xDC00);
            i += 1;
        } else if (cp >= 0xD800 and cp <= 0xDFFF) cp = 0xFFFD;
        if (n + 4 > out.len) break;
        n += std.unicode.utf8Encode(cp, out[n..]) catch break;
    }
    return out[0..n];
}

const Record = struct { frn: u64, parent: u64, reason: u32, is_dir: bool, name: []const u8 };

/// Walks the USN_RECORD_V2 entries of an FSCTL reply (after its 8-byte cursor).
fn forEachRecord(buf: []align(8) const u8, ctx: anytype, comptime f: fn (@TypeOf(ctx), Record) Allocator.Error!void) Allocator.Error!void {
    var off: usize = 8;
    var name_buf: [1024]u8 = undefined;
    while (off + @sizeOf(w.USN_RECORD_V2) <= buf.len) {
        const rec: *align(1) const w.USN_RECORD_V2 = @ptrCast(buf[off..].ptr);
        const len = rec.RecordLength;
        if (len == 0 or off + len > buf.len) break;
        const name_off = off + rec.FileNameOffset;
        const name_bytes = rec.FileNameLength;
        var name: []const u8 = "";
        if (name_bytes > 0 and name_off + name_bytes <= off + len) {
            const units: []align(1) const u16 = @ptrCast(buf[name_off .. name_off + (name_bytes & ~@as(usize, 1))]);
            name = nameUtf8(units, &name_buf);
        }
        try f(ctx, .{
            .frn = rec.FileReferenceNumber & volume.frn_mask,
            .parent = rec.ParentFileReferenceNumber & volume.frn_mask,
            .reason = rec.Reason,
            .is_dir = rec.FileAttributes & w.FILE_ATTRIBUTE_DIRECTORY != 0,
            .name = name,
        });
        off += len;
    }
}

fn addScanned(vol: *VolumeIndex, r: Record) Allocator.Error!void {
    if (r.name.len == 0 or std.mem.eql(u8, r.name, ".") or std.mem.eql(u8, r.name, "..")) return;
    if (r.parent == volume.root_frn and r.name[0] == '$') return;
    try vol.pushBulk(r.frn, r.parent, r.name, r.is_dir);
}

/// The whole volume from its MFT (FSCTL_ENUM_USN_DATA); records the journal
/// cursor so `pollUsn` can follow changes.
pub fn scanNtfs(gpa: Allocator, letter: u8, cancel: ?*const std.atomic.Value(bool)) ScanError!VolumeIndex {
    if (!is_windows) return error.Unsupported;
    const h = openVolume(letter) orelse return error.AccessDenied;
    defer _ = w.CloseHandle(h);
    var journal: w.USN_JOURNAL_DATA_V0 = .{};
    var ret: u32 = 0;
    const has_journal = w.DeviceIoControl(h, w.FSCTL_QUERY_USN_JOURNAL, null, 0, &journal, @sizeOf(w.USN_JOURNAL_DATA_V0), &ret, null) != 0;
    var vol = try VolumeIndex.init(gpa, &.{ std.ascii.toUpper(letter), ':', '\\' });
    errdefer vol.deinit();
    try vol.entries.ensureTotalCapacity(gpa, 262_144);
    try vol.frn_sorted.ensureTotalCapacity(gpa, 262_144);
    try vol.names.ensureTotalCapacity(gpa, 6 * 1024 * 1024);
    if (has_journal) {
        vol.journal_id = journal.UsnJournalID;
        vol.next_usn = journal.NextUsn;
    }
    var med: w.MFT_ENUM_DATA_V0 = .{ .StartFileReferenceNumber = 0, .LowUsn = 0, .HighUsn = if (has_journal) journal.NextUsn else std.math.maxInt(i64) };
    const buf = try gpa.alignedAlloc(u8, .@"8", 64 * 1024);
    defer gpa.free(buf);
    while (true) {
        if (cancel) |c| if (c.load(.monotonic)) break;
        var returned: u32 = 0;
        if (w.DeviceIoControl(h, w.FSCTL_ENUM_USN_DATA, &med, @sizeOf(w.MFT_ENUM_DATA_V0), buf.ptr, @intCast(buf.len), &returned, null) == 0 or returned <= 8) break;
        med.StartFileReferenceNumber = std.mem.readInt(u64, buf[0..8], .little);
        try forEachRecord(buf[0..returned], &vol, addScanned);
    }
    vol.finalizeScan();
    return vol;
}

const Poll = struct { vol: *VolumeIndex, applied: usize = 0 };

fn applyUsn(p: *Poll, r: Record) Allocator.Error!void {
    if (r.reason & w.USN_REASON_FILE_DELETE != 0) {
        p.vol.remove(r.frn);
        p.applied += 1;
    } else if (r.reason & (w.USN_REASON_FILE_CREATE | w.USN_REASON_RENAME_NEW_NAME) != 0) {
        if (r.name.len == 0 or (r.parent == volume.root_frn and r.name[0] == '$')) return;
        try p.vol.upsert(r.frn, r.parent, r.name, r.is_dir);
        p.applied += 1;
    }
}

/// Applies USN journal changes since `vol.next_usn` (creates, renames,
/// deletes); returns how many. 0 for volumes without a journal.
pub fn pollUsn(gpa: Allocator, vol: *VolumeIndex) usize {
    if (!is_windows or vol.journal_id == 0 or vol.root.len == 0) return 0;
    const h = openVolume(vol.root[0]) orelse return 0;
    defer _ = w.CloseHandle(h);
    const buf = gpa.alignedAlloc(u8, .@"8", 32 * 1024) catch return 0;
    defer gpa.free(buf);
    var p: Poll = .{ .vol = vol };
    for (0..8) |_| {
        const rd: w.READ_USN_JOURNAL_DATA_V0 = .{
            .StartUsn = vol.next_usn,
            .ReasonMask = w.USN_REASON_FILE_CREATE | w.USN_REASON_FILE_DELETE | w.USN_REASON_RENAME_NEW_NAME | w.USN_REASON_RENAME_OLD_NAME | w.USN_REASON_CLOSE,
            .ReturnOnlyOnClose = 0,
            .Timeout = 0,
            .BytesToWaitFor = 0,
            .UsnJournalID = vol.journal_id,
        };
        var returned: u32 = 0;
        if (w.DeviceIoControl(h, w.FSCTL_READ_USN_JOURNAL, &rd, @sizeOf(w.READ_USN_JOURNAL_DATA_V0), buf.ptr, @intCast(buf.len), &returned, null) == 0 or returned <= 8) break;
        vol.next_usn = std.mem.readInt(i64, buf[0..8], .little);
        forEachRecord(buf[0..returned], &p, applyUsn) catch break;
        // A reply well short of the buffer means the journal head was reached.
        if (returned < buf.len - 1024) break;
    }
    return p.applied;
}

test "drive selection and UTF-16 names" {
    try std.testing.expect(driveSelected('C', &.{}));
    try std.testing.expect(driveSelected('c', &.{ "D", " c:\\" }));
    try std.testing.expect(!driveSelected('E', &.{"D"}));
    var out: [64]u8 = undefined;
    const units = [_]u16{ 'A', 0x5C55, 0xD83D, 0xDE00, 0xD800, 'z' };
    try std.testing.expectEqualStrings("A展😀\u{FFFD}z", nameUtf8(&units, &out));
    if (!is_windows) {
        try std.testing.expectEqual(@as(usize, 0), (try listFixedDrives(std.testing.allocator, &.{})).len);
        try std.testing.expectError(error.Unsupported, scanNtfs(std.testing.allocator, 'C', null));
    }
}
