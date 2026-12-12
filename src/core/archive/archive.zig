//! core/archive: browse, read, extract and create archives (the shared
//! module behind explorer-fs and file-preview). Import only this file.
//!
//! Native (pure Zig, every OS): zip read (stored, deflate, bzip2, LZMA,
//! zstd; ZIP64; UTF-8/CP437/legacy code page names; ZipCrypto and WinZip
//! AES-128/256) and write (deflate, ZIP64, AES-256 or ZipCrypto), tar
//! (ustar/pax/gnu) read and write, tar.gz/tgz read and write, tar.bz2,
//! tar.xz, tar.zst and plain .gz read, 7z read (LZMA, LZMA2, Copy, BCJ x86,
//! deflate, bzip2, solid blocks, encoded headers, 7zAES).
//! Through tools (Windows only, error.Unsupported elsewhere): RAR and any
//! archive the native readers reject (7z.exe when installed, else
//! `%SystemRoot%\System32\tar.exe`), and creating 7z and tar.xz.
//!
//! Inner paths are `/`-separated; listings name entries
//! `archive://<archive>|<inner>`. Password errors map to the
//! "ARCHIVE_PASSWORD_REQUIRED:" / "ARCHIVE_INVALID_PASSWORD:" messages
//! (`describe`). Entries that would leave the destination fail the
//! extraction with error.UnsafePath (zip-slip).
const std = @import("std");
const fs = @import("../fs/fs.zig");
const names = @import("names.zig");
const index = @import("index.zig");
const browse = @import("browse.zig");
const conflicts = @import("conflicts.zig");
const extract_mod = @import("extract.zig");
const compress_mod = @import("compress.zig");
const job = @import("job.zig");
const progress = @import("progress.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;
const types = fs.types;

pub const Error = progress.Error;
pub const Progress = progress.Progress;
pub const JobId = job.JobId;
pub const JobOptions = job.Options;
pub const EntryData = browse.EntryData;
pub const Kind = names.Kind;

/// Whether `path` names an archive this module can open (by extension;
/// .3mf counts as zip, .rar needs a tool on Windows).
pub const isSupportedArchive = names.isSupportedArchive;
pub const kindOf = names.kindOf;
/// A short sentence for an archive error.
pub const message = progress.message;
/// Like `message`, naming the archive format or path where it helps (owned by `gpa`).
pub const describe = progress.describe;
/// Where `entry` lands when the selection `selected` is extracted.
pub const matchSelected = browse.matchSelected;
pub const isSafeRel = names.isSafeRel;

/// The archive service: a small cache of parsed indices (keyed by path,
/// size and mtime) for browsing, plus background jobs.
pub const Archives = struct {
    gpa: Allocator,
    io: Io,
    cache: index.Cache,
    jobs: job.Jobs,

    pub fn init(gpa: Allocator, io: Io) Archives {
        return .{ .gpa = gpa, .io = io, .cache = .init(gpa, io), .jobs = .init(gpa, io) };
    }

    /// Cancels running jobs (they finish on their own) and frees the cache.
    pub fn deinit(a: *Archives) void {
        a.jobs.deinit();
        a.cache.deinit();
    }

    /// Children of `inner_dir` ("" = root) inside `archive_path`.
    pub fn listArchiveDir(a: *Archives, archive_path: []const u8, inner_dir: []const u8, password: ?[]const u8) !types.Listing {
        return browse.listArchiveDir(a.gpa, a.io, &a.cache, archive_path, inner_dir, password);
    }

    /// Up to `limit` bytes of one entry (file-preview, .3mf parts). Free `data` with `gpa`.
    pub fn readEntry(a: *Archives, archive_path: []const u8, entry_name: []const u8, limit: usize, password: ?[]const u8) !EntryData {
        return browse.readEntry(a.gpa, a.io, &a.cache, archive_path, entry_name, limit, password);
    }

    /// Entries that already exist when extracting straight into `dest_dir` (in `arena`).
    pub fn inspectExtractConflicts(a: *Archives, arena: Allocator, archive_path: []const u8, dest_dir: []const u8, password: ?[]const u8) ![]types.ExtractConflictItem {
        return conflicts.inspect(arena, a.gpa, a.io, &a.cache, archive_path, dest_dir, password);
    }

    /// Extracts the selected inner paths into `dest_dir`, each under its
    /// own name; returns the top-level paths written (in `arena`).
    pub fn extractArchiveEntries(a: *Archives, arena: Allocator, archive_path: []const u8, entries: []const []const u8, dest_dir: []const u8, policy: types.ConflictPolicy, password: ?[]const u8) ![]const []const u8 {
        return browse.extractArchiveEntries(arena, a.gpa, a.io, &a.cache, archive_path, entries, dest_dir, policy, password, null);
    }

    /// Synchronous whole-archive extraction; returns the folder written (owned by `gpa`).
    pub fn extract(a: *Archives, archive_path: []const u8, dest_dir: []const u8, into_subfolder: bool, rules: []const types.ExtractConflictRule, default_policy: types.ConflictPolicy, password: ?[]const u8) ![]u8 {
        return extract_mod.extractArchive(a.gpa, a.io, &a.cache, archive_path, dest_dir, into_subfolder, rules, default_policy, password, null);
    }

    /// Synchronous compression; returns the archive path (owned by `gpa`).
    pub fn compress(a: *Archives, sources: []const []const u8, dest_dir: []const u8, name: ?[]const u8, format: types.ArchiveFormat, password: ?[]const u8) ![]u8 {
        return compress_mod.compress(a.gpa, a.io, sources, dest_dir, name, format, password, null);
    }

    /// Forgets the cached index of `archive_path` (after it was rewritten).
    pub fn invalidate(a: *Archives, archive_path: []const u8) void {
        a.cache.invalidate(archive_path);
    }

    pub fn startCompress(a: *Archives, sources: []const []const u8, dest_dir: []const u8, name: ?[]const u8, format: types.ArchiveFormat, password: ?[]const u8, options: JobOptions) !JobId {
        return a.jobs.startCompress(sources, dest_dir, name, format, password, options);
    }

    pub fn startExtract(a: *Archives, archive_path: []const u8, dest_dir: []const u8, into_subfolder: bool, password: ?[]const u8, options: JobOptions) !JobId {
        return a.jobs.startExtract(archive_path, dest_dir, into_subfolder, password, options);
    }

    pub fn startExtractWithConflicts(a: *Archives, archive_path: []const u8, dest_dir: []const u8, into_subfolder: bool, rules: []const types.ExtractConflictRule, default_policy: types.ConflictPolicy, password: ?[]const u8, options: JobOptions) !JobId {
        return a.jobs.startExtractWithConflicts(archive_path, dest_dir, into_subfolder, rules, default_policy, password, options);
    }

    /// A snapshot of job `id` in `arena`; null for an unknown id.
    pub fn poll(a: *Archives, id: JobId, arena: Allocator) !?types.ArchiveProgress {
        return a.jobs.poll(id, arena);
    }

    pub fn cancel(a: *Archives, id: JobId) void {
        a.jobs.cancel(id);
    }

    pub fn release(a: *Archives, id: JobId) void {
        a.jobs.release(id);
    }

    pub fn cancelAll(a: *Archives) void {
        a.jobs.cancelAll();
    }
};

test {
    _ = @import("stream.zig");
    _ = @import("names.zig");
    _ = @import("lzma.zig");
    _ = @import("bzip2.zig");
    _ = @import("bcj.zig");
    _ = @import("xz.zig");
    _ = @import("zip_crypto.zig");
    _ = @import("zip_read.zig");
    _ = @import("zip_write.zig");
    _ = @import("tar.zig");
    _ = @import("sevenz.zig");
    _ = @import("tests_7z.zig");
    _ = @import("progress.zig");
    _ = @import("compressed.zig");
    _ = @import("tool.zig");
    _ = @import("testutil.zig");
    _ = @import("index.zig");
    _ = @import("walk.zig");
    _ = @import("conflicts.zig");
    _ = @import("extract.zig");
    _ = @import("browse.zig");
    _ = @import("compress.zig");
    _ = @import("job.zig");
    _ = @import("tests_roundtrip.zig");
    _ = @import("tests_extract.zig");
    _ = @import("tests_jobs.zig");
    _ = @import("../../platform/win32/codepage.zig");
}
