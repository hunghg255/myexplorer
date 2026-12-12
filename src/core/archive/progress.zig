//! What every archive operation shares: the errors it returns (with the
//! text VeloFiles showed, password tags included) and `Progress`, the
//! counters and cancel flag that jobs poll and synchronous calls ignore.
const std = @import("std");
const fs = @import("../fs/fs.zig");
const names = @import("names.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Error = error{
    /// The entry is encrypted and no password was given.
    PasswordRequired,
    InvalidPassword,
    /// An entry path leaves the destination (zip-slip).
    UnsafePath,
    UnsupportedFormat,
    /// A compression method or filter this reader lacks (and no tool took over).
    UnsupportedMethod,
    CorruptArchive,
    ChecksumMismatch,
    ArchiveNotFound,
    DestinationNotDirectory,
    DestinationEmpty,
    NoEntriesSelected,
    EntriesNotFound,
    EntryNotFound,
    NothingToCompress,
    NameHasSeparator,
    /// The system archive tool (bsdtar, 7-Zip) failed.
    ToolFailed,
    Cancelled,
    Unsupported,
};

/// Data errors that mean "wrong password" when the data was encrypted.
pub fn isDataError(err: anyerror) bool {
    return switch (err) {
        error.CorruptArchive, error.ChecksumMismatch, error.EndOfStream, error.ReadFailed => true,
        else => false,
    };
}

fn formatName(path: []const u8) []const u8 {
    const kind = names.kindOf(path) orelse return "";
    return switch (kind) {
        .zip => "ZIP ",
        .seven_z => "7z ",
        .rar => "RAR ",
        else => "",
    };
}

/// A short sentence for `err` (job errors, toasts).
pub fn message(err: anyerror) []const u8 {
    return switch (err) {
        error.PasswordRequired => fs.types.archive_password_required ++ " This archive is encrypted.",
        error.InvalidPassword => fs.types.archive_invalid_password ++ " Incorrect password for this archive.",
        error.UnsafePath => "Blocked unsafe path in archive.",
        error.UnsupportedFormat => "Unsupported archive format.",
        error.UnsupportedMethod => "The archive uses a compression method that is not supported.",
        error.CorruptArchive, error.EndOfStream => "The archive is damaged or not a valid archive.",
        error.ChecksumMismatch => "The archive is damaged (checksum mismatch).",
        error.ArchiveNotFound => "The archive does not exist.",
        error.DestinationEmpty => "Destination folder cannot be empty.",
        error.NoEntriesSelected => "No archive entries specified for extraction.",
        error.EntriesNotFound => "None of the selected entries were found in the archive.",
        error.EntryNotFound => "The entry was not found in the archive.",
        error.NothingToCompress => "No items selected to compress.",
        error.NameHasSeparator => "Archive name cannot contain path separators.",
        error.ToolFailed => "The system archive tool failed.",
        else => fs.message(err),
    };
}

/// VeloFiles' sentence for `err` about the archive or folder `subject`,
/// e.g. `ARCHIVE_PASSWORD_REQUIRED: This ZIP archive is encrypted.`.
pub fn describe(gpa: Allocator, err: anyerror, subject: []const u8) ![]u8 {
    return switch (err) {
        error.PasswordRequired => gpa.print("{s} This {s}archive is encrypted.", .{ fs.types.archive_password_required, formatName(subject) }),
        error.InvalidPassword => gpa.print("{s} Incorrect password for {s}archive.", .{ fs.types.archive_invalid_password, formatName(subject) }),
        error.ArchiveNotFound => gpa.print("Archive “{s}” does not exist.", .{subject}),
        error.DestinationNotDirectory => gpa.print("Destination “{s}” is not a directory.", .{subject}),
        else => gpa.dupe(u8, message(err)),
    };
}

pub const Progress = struct {
    io: Io,
    cancel: std.atomic.Value(bool) = .init(false),
    total_bytes: std.atomic.Value(u64) = .init(0),
    processed_bytes: std.atomic.Value(u64) = .init(0),
    total_items: std.atomic.Value(u64) = .init(0),
    processed_items: std.atomic.Value(u64) = .init(0),
    name_lock: Io.Mutex = .init,
    name_buf: [512]u8 = undefined,
    name_len: usize = 0,
    /// Tests only: a sleep per chunk so cancel can land mid-operation.
    throttle_ns: u64 = 0,

    pub fn init(io: Io) Progress {
        return .{ .io = io };
    }

    pub fn cancelled(p: *const Progress) bool {
        return p.cancel.load(.acquire);
    }

    pub fn check(p: *const Progress) error{Cancelled}!void {
        if (p.cancelled()) return error.Cancelled;
    }

    pub fn requestCancel(p: *Progress) void {
        p.cancel.store(true, .release);
    }

    pub fn setTotals(p: *Progress, bytes: u64, items: u64) void {
        p.total_bytes.store(bytes, .monotonic);
        p.total_items.store(items, .monotonic);
    }

    pub fn addBytes(p: *Progress, n: u64) void {
        _ = p.processed_bytes.fetchAdd(n, .monotonic);
        if (p.throttle_ns > 0) p.io.sleep(.fromNanoseconds(p.throttle_ns), .awake) catch {};
    }

    pub fn addItems(p: *Progress, n: u64) void {
        _ = p.processed_items.fetchAdd(n, .monotonic);
    }

    /// Shows the last component of `name` (`/` or `\` separated).
    pub fn setName(p: *Progress, full: []const u8) void {
        const trimmed = std.mem.trimEnd(u8, full, "/\\");
        const base = if (std.mem.findLastAny(u8, trimmed, "/\\")) |i| trimmed[i + 1 ..] else trimmed;
        const shown = if (base.len == 0) full else base;
        p.name_lock.lockUncancelable(p.io);
        defer p.name_lock.unlock(p.io);
        p.name_len = @min(shown.len, p.name_buf.len);
        @memcpy(p.name_buf[0..p.name_len], shown[0..p.name_len]);
    }

    pub fn currentName(p: *Progress, arena: Allocator) ![]u8 {
        p.name_lock.lockUncancelable(p.io);
        defer p.name_lock.unlock(p.io);
        return arena.dupe(u8, p.name_buf[0..p.name_len]);
    }
};

test "messages carry the password tags" {
    try std.testing.expect(std.mem.startsWith(u8, message(error.PasswordRequired), "ARCHIVE_PASSWORD_REQUIRED:"));
    const gpa = std.testing.allocator;
    const s = try describe(gpa, error.InvalidPassword, "C:\\a.7z");
    defer gpa.free(s);
    try std.testing.expectEqualStrings("ARCHIVE_INVALID_PASSWORD: Incorrect password for 7z archive.", s);
    var p: Progress = .init(std.testing.io);
    p.setName("dir/sub/file.txt");
    const n = try p.currentName(gpa);
    defer gpa.free(n);
    try std.testing.expectEqualStrings("file.txt", n);
}
