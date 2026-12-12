//! core/fs: the file-system backend (VeloFiles' explorer-fs, without
//! archives: see core/archive). Others import only this file.
//!
//! Conventions: functions that return several strings take an `arena`
//! and allocate everything there; functions returning one string take a
//! `gpa` and the caller frees it. Long work runs on core/jobs workers:
//! `Transfers`, `Deletes`, `FolderSizes` hand out job ids that the UI polls.
//! Errors are Zig errors; `message(err)` / `describe(gpa, err, subject)`
//! give the text for toasts.
const std = @import("std");

pub const types = @import("types.zig");
pub const FileKind = types.FileKind;
pub const FileEntry = types.FileEntry;
pub const Listing = types.Listing;
pub const PathSegment = types.PathSegment;
pub const QuickAccessId = types.QuickAccessId;
pub const QuickAccessItem = types.QuickAccessItem;
pub const TransferPair = types.TransferPair;
pub const TransferKind = types.TransferKind;
pub const ConflictPolicy = types.ConflictPolicy;
pub const TransferPlanItem = types.TransferPlanItem;
pub const TransferResult = types.TransferResult;
pub const JobState = types.JobState;
pub const TransferProgress = types.TransferProgress;
pub const DeleteProgress = types.DeleteProgress;
pub const FolderSize = types.FolderSize;
pub const FolderSizeProgress = types.FolderSizeProgress;
pub const EntryProperties = types.EntryProperties;
pub const virtual = types.virtual;

const errors = @import("errors.zig");
pub const Error = errors.Error;
pub const message = errors.message;
pub const describe = errors.describe;

const places = @import("places.zig");
pub const homeDir = places.homeDir;
pub const currentDir = places.currentDir;
pub const quickAccess = places.quickAccess;
pub const getEnv = places.getEnv;

const paths = @import("paths.zig");
pub const parentDir = paths.parentDir;
pub const baseName = paths.baseName;
pub const pathSegments = paths.pathSegments;
pub const normalizePathKey = paths.normalizePathKey;
pub const normalizeListingPath = paths.normalizeListingPath;
pub const pathStartsWith = paths.pathStartsWith;
pub const isSupportedArchive = paths.isSupportedArchive;
pub const validateEntryName = paths.validateEntryName;
pub const uniqueDestination = paths.uniqueDestination;
pub const copyName = paths.copyName;
pub const joinPath = paths.join;
pub const exists = paths.exists;
pub const isDir = paths.isDir;

const kinds = @import("kinds.zig");
pub const classifyKind = kinds.classifyKind;
pub const isHidden = kinds.isHidden;
pub const isProtectedSystem = kinds.isProtectedSystem;

const list = @import("list.zig");
pub const listDir = list.listDir;
pub const statEntries = list.statEntries;

const ops = @import("ops.zig");
pub const createDir = ops.createDir;
pub const createFile = ops.createFile;
pub const writeTextFile = ops.writeTextFile;
pub const renameEntry = ops.renameEntry;
pub const deleteEntries = ops.deleteEntries;
pub const moveExact = ops.moveExact;
pub const copyEntries = ops.copyEntries;
pub const moveEntries = ops.moveEntries;
pub const transferEntries = ops.transferEntries;
pub const transferEntryWithPolicy = ops.transferEntryWithPolicy;

pub const JobId = @import("registry.zig").JobId;
pub const Transfers = @import("transfer.zig").Transfers;
pub const TransferOptions = @import("transfer.zig").Options;
pub const Deletes = @import("delete_job.zig").Deletes;
pub const FolderSizes = @import("folder_size.zig").FolderSizes;
pub const Watcher = @import("watch.zig").Watcher;

const properties = @import("properties.zig");
pub const inspectProperties = properties.inspectProperties;
pub const computeSha256 = properties.computeSha256;
pub const Sha256Hex = properties.Sha256Hex;

test {
    _ = errors;
    _ = kinds;
    _ = places;
    _ = @import("registry.zig");
    _ = @import("../../platform/win32/fs.zig");
    _ = @import("tests_paths.zig");
    _ = @import("tests_ops.zig");
    _ = @import("tests_jobs.zig");
    _ = @import("tests_copy.zig");
    _ = @import("tests_misc.zig");
}
