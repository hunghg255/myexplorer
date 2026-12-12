//! Public types of core/git. Strings in results are allocated in the
//! caller's arena.
const std = @import("std");

/// TortoiseGit-style status of a file or folder.
pub const StatusKind = enum {
    /// Not in a repository, skipped, or unavailable.
    none,
    /// Tracked and clean (no dirty descendants).
    clean,
    /// Matched by .gitignore (only reported with `include_ignored`).
    ignored,
    untracked,
    added,
    deleted,
    modified,
    /// Unmerged conflict: the highest bubbling priority.
    conflict,

    /// Folder bubbling priority of dirty states (higher wins).
    pub fn dirtyRank(k: StatusKind) u8 {
        return switch (k) {
            .conflict => 5,
            .modified => 4,
            .deleted => 3,
            .added => 2,
            .untracked => 1,
            .clean, .ignored, .none => 0,
        };
    }

    /// Whichever dirty status has the higher priority (`k` wins ties).
    pub fn mergeDirty(k: StatusKind, other: StatusKind) StatusKind {
        return if (other.dirtyRank() > k.dirtyRank()) other else k;
    }
};

pub const Environment = struct {
    available: bool,
    /// e.g. "2.47.1.windows.1"; empty when unavailable.
    version: []const u8 = "",
    executable_path: []const u8 = "",
    error_message: ?[]const u8 = null,
};

pub const EntryStatus = struct {
    /// The path the caller supplied.
    path: []const u8,
    status: StatusKind,
    is_repo_root: bool = false,
    /// Repo roots only.
    branch: ?[]const u8 = null,
    ahead: u32 = 0,
    behind: u32 = 0,
};

pub const RepoSummary = struct {
    repo_root: []const u8,
    /// The branch, or the short commit when HEAD is detached.
    branch: []const u8,
    detached: bool = false,
    ahead: u32 = 0,
    behind: u32 = 0,
    modified_count: u32 = 0,
    staged_count: u32 = 0,
    untracked_count: u32 = 0,
    conflict_count: u32 = 0,
    is_clean: bool = true,
};

pub const PollSnapshot = struct {
    job_id: u32,
    done: bool,
    repo_summary: ?RepoSummary,
    /// Entries resolved since the previous poll.
    updates: []EntryStatus,
};

pub const QueryOptions = struct {
    include_ignored: bool = false,
    scan_child_repos: bool = false,
    local_drives_only: bool = true,
    /// Clamped to 1..60.
    timeout_secs: u32 = 15,
    /// Clamped to 1..256.
    max_child_repos: u32 = 64,
    /// Clamped to 1..4.
    max_concurrency: u32 = 2,
    /// Ignore cached status and error cooldowns.
    force: bool = false,
};

/// A child of the browsed folder to resolve.
pub const Child = struct { path: []const u8, is_dir: bool };

pub const Error = error{
    GitUnavailable,
    SpawnFailed,
    TimedOut,
    CommandFailed,
    Cooldown,
    EmptyPath,
};

test "dirty rank orders conflict above everything" {
    const k = StatusKind;
    try std.testing.expect(k.conflict.dirtyRank() > k.modified.dirtyRank());
    try std.testing.expect(k.modified.dirtyRank() > k.deleted.dirtyRank());
    try std.testing.expect(k.deleted.dirtyRank() > k.added.dirtyRank());
    try std.testing.expect(k.added.dirtyRank() > k.untracked.dirtyRank());
    try std.testing.expectEqual(@as(u8, 0), k.clean.dirtyRank());
    try std.testing.expectEqual(k.modified, k.added.mergeDirty(.modified));
    try std.testing.expectEqual(k.modified, k.modified.mergeDirty(.added));
    try std.testing.expectEqual(k.added, k.clean.mergeDirty(.added));
}
