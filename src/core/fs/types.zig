//! The file-system types every area shares (VeloFiles' explorer-fs types).
//! Strings in these structs are owned by whoever made the value; listings
//! own theirs in an arena (`Listing.arena`).
const std = @import("std");

pub const FileKind = enum { folder, image, code, document, archive, audio, video, executable, file };

pub const FileEntry = struct {
    name: []const u8,
    /// Full path, Windows separators on Windows.
    path: []const u8,
    is_dir: bool,
    is_hidden: bool,
    /// Bytes; 0 for folders (their size comes from folder-size jobs).
    size: u64,
    /// Milliseconds since the Unix epoch; 0 when unknown.
    modified_ms: i64,
    /// Lowercase, without the dot; "" for none and for folders.
    extension: []const u8,
    kind: FileKind,
};

/// A directory listing (or an archive folder, or a virtual view's items).
pub const Listing = struct {
    arena: std.heap.ArenaAllocator,
    path: []const u8,
    entries: []FileEntry,

    pub fn deinit(l: *Listing) void {
        l.arena.deinit();
    }
};

pub const PathSegment = struct { label: []const u8, path: []const u8 };

pub const QuickAccessId = enum { home, desktop, downloads, documents, pictures, music, videos };
pub const QuickAccessItem = struct { id: QuickAccessId, label: []const u8, path: []const u8 };

pub const TransferPair = struct { from: []const u8, to: []const u8 };
pub const TransferKind = enum { copy, move };
pub const ConflictPolicy = enum { keep_both, overwrite, skip };
pub const TransferPlanItem = struct { source: []const u8, policy: ConflictPolicy };

/// Outcome of a batch transfer up to and including the first failed source.
pub const TransferResult = struct {
    /// Transferred entries, in input order, with resolved destination names.
    completed: []TransferPair,
    /// First failure (`“<source>”: <reason>`), if the batch stopped early.
    error_message: ?[]const u8 = null,
};

pub const JobState = enum { running, paused, done, cancelled, failed };

/// A snapshot of a transfer job, copied out under the job's lock. Strings and
/// slices live in the allocator passed to `poll`.
pub const TransferProgress = struct {
    state: JobState,
    total_bytes: u64,
    transferred_bytes: u64,
    total_items: u64,
    processed_items: u64,
    /// Name of the item being copied.
    current_name: []const u8,
    bytes_per_sec: u64,
    skipped_count: u32,
    error_message: ?[]const u8,
    /// Links inside copied folders that could not be made again (Windows
    /// without the symlink privilege); their targets were not copied.
    skipped_links: u32 = 0,
    /// Transferred `(from, to)` pairs so far, in input order.
    completed: []const TransferPair = &.{},
    /// Destinations that replaced an existing item (`overwrite`).
    overwritten_destinations: []const []const u8 = &.{},
};

pub const DeleteProgress = struct {
    state: JobState,
    total_items: u64,
    processed_items: u64,
    total_bytes: u64,
    deleted_bytes: u64,
    current_name: []const u8,
    error_message: ?[]const u8,
    /// Input paths that are completely removed so far.
    removed_top_level: []const []const u8 = &.{},
};

pub const ArchiveFormat = enum { zip, seven_z, tar, tar_gz, tar_xz };
pub const ArchiveJobKind = enum { compress, extract };

pub const ArchiveProgress = struct {
    kind: ArchiveJobKind,
    state: JobState,
    total_bytes: u64,
    processed_bytes: u64,
    total_items: u64,
    processed_items: u64,
    current_name: []const u8,
    output_path: ?[]const u8,
    error_message: ?[]const u8,
};

/// An archive entry whose extraction target already exists (`inspectExtractConflicts`).
pub const ExtractConflictItem = struct {
    /// Normalized `/`-separated path inside the archive.
    relative_path: []const u8,
    /// The incoming entry (`archive://<archive>|<relative_path>`).
    source: FileEntry,
    /// What is on disk now.
    existing: FileEntry,
};

/// The policy for one conflicting archive entry.
pub const ExtractConflictRule = struct { relative_path: []const u8, policy: ConflictPolicy };

pub const FolderSize = struct { path: []const u8, bytes: u64, file_count: u64 };

/// A snapshot of a folder-size job; `newly_completed` holds the folders
/// finished since the previous poll (drained by it).
pub const FolderSizeProgress = struct {
    done: bool,
    cancelled: bool,
    total_folders: u64,
    completed_folders: u64,
    newly_completed: []const FolderSize = &.{},
};

pub const EntryProperties = struct {
    name: []const u8,
    path: []const u8,
    parent_path: []const u8,
    is_dir: bool,
    is_readonly: bool,
    is_hidden: bool,
    total_bytes: u64,
    file_count: u64,
    folder_count: u64,
    created_ms: i64,
    modified_ms: i64,
};

/// Error tags shown to users (VeloFiles matches these prefixes).
pub const archive_password_required = "ARCHIVE_PASSWORD_REQUIRED:";
pub const archive_invalid_password = "ARCHIVE_INVALID_PASSWORD:";

/// Virtual paths (tab panes show these instead of folders).
pub const virtual = struct {
    pub const home = "home://";
    pub const settings = "settings://";
    pub const trash = "trash://";
    pub const linux = "linux://";
    pub const disktree = "disktree://";
    pub const tag = "tag://";
    pub const archive = "archive://";
    /// Separates the archive's path from the folder inside it.
    pub const archive_sep = '|';
};

test "types compile" {
    const e: FileEntry = .{ .name = "a.txt", .path = "/a.txt", .is_dir = false, .is_hidden = false, .size = 1, .modified_ms = 0, .extension = "txt", .kind = .document };
    try std.testing.expect(!e.is_dir);
}
