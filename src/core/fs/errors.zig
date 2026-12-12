//! The errors core/fs returns beside std's, and the English text the UI
//! shows for them (toasts). VeloFiles' wording is kept.
const std = @import("std");

pub const Error = error{
    NameEmpty,
    NameInvalid,
    NameHasSeparator,
    NameHasInvalidChars,
    NameTrailingSpaceOrPeriod,
    NameReserved,
    /// The target name is taken.
    AlreadyExists,
    DestinationNotDirectory,
    /// A folder copied or moved into itself or a folder under it.
    IntoItself,
    /// Overwriting an entry with itself.
    OverwriteSelf,
    /// The source path no longer exists.
    SourceMissing,
    /// `moveExact`: the target exists.
    DestinationExists,
    /// `moveExact`: the target's folder does not exist.
    DestinationParentMissing,
    RootRename,
    InvalidSource,
    /// A move across drives copied everything but could not delete all of
    /// the source: the destination is complete, the rest stays at the source.
    SourceNotRemoved,
    Cancelled,
    Unsupported,
};

/// A short sentence for `err`, for toasts and job error messages.
pub fn message(err: anyerror) []const u8 {
    return switch (err) {
        error.NameEmpty => "Name cannot be empty.",
        error.NameInvalid => "Invalid name.",
        error.NameHasSeparator => "Name cannot contain path separators.",
        error.NameHasInvalidChars => "Name cannot contain invalid characters (\\ / : * ? \" < > |).",
        error.NameTrailingSpaceOrPeriod => "Name cannot end with a space or period.",
        error.NameReserved => "The name is a reserved device name.",
        error.AlreadyExists, error.PathAlreadyExists => "An item with this name already exists.",
        error.DestinationNotDirectory => "The destination is not a directory.",
        error.IntoItself => "Cannot transfer a folder into itself.",
        error.OverwriteSelf => "Cannot overwrite an item with itself.",
        error.SourceMissing => "The item no longer exists.",
        error.DestinationExists => "The destination already exists.",
        error.DestinationParentMissing => "The destination folder does not exist.",
        error.RootRename => "Cannot rename a root directory.",
        error.InvalidSource => "Invalid source path.",
        error.SourceNotRemoved => "Copied, but could not finish removing the source.",
        error.Cancelled, error.Canceled => "Cancelled.",
        error.Unsupported => "Not supported on this system.",
        error.FileNotFound => "The system cannot find the file specified.",
        error.AccessDenied, error.PermissionDenied => "Access is denied.",
        error.NotDir => "Not a directory.",
        error.IsDir => "Is a directory.",
        error.DirNotEmpty => "The directory is not empty.",
        error.NoSpaceLeft, error.DiskQuota => "There is not enough space on the disk.",
        error.NameTooLong => "The file name is too long.",
        error.BadPathName, error.InvalidWtf8, error.InvalidUtf8 => "The path is invalid.",
        error.FileBusy, error.DeviceBusy => "The file is in use by another process.",
        error.ReadOnlyFileSystem => "The file system is read-only.",
        error.CrossDevice => "The item is on another drive.",
        error.NetworkNotFound => "The network path was not found.",
        error.OutOfMemory => "Out of memory.",
        error.SymLinkLoop => "Too many levels of symbolic links.",
        else => @errorName(err),
    };
}

/// VeloFiles' full sentence for `err` about `subject` (a name or a path),
/// e.g. `“a.txt” already exists.`; other errors give `message(err)`.
pub fn describe(gpa: std.mem.Allocator, err: anyerror, subject: []const u8) ![]u8 {
    return switch (err) {
        error.AlreadyExists, error.PathAlreadyExists => gpa.print("“{s}” already exists.", .{subject}),
        error.NameReserved => gpa.print("“{s}” is a reserved device name.", .{subject}),
        error.DestinationNotDirectory => gpa.print("Destination “{s}” is not a directory.", .{subject}),
        error.SourceMissing => gpa.print("“{s}” no longer exists.", .{subject}),
        error.DestinationExists => gpa.print("Destination “{s}” already exists.", .{subject}),
        error.DestinationParentMissing => gpa.print("Destination folder “{s}” does not exist.", .{subject}),
        else => gpa.dupe(u8, message(err)),
    };
}

test "messages keep VeloFiles' wording" {
    try std.testing.expectEqualStrings("Cannot transfer a folder into itself.", message(error.IntoItself));
    try std.testing.expectEqualStrings("Name cannot end with a space or period.", message(error.NameTrailingSpaceOrPeriod));
    const gpa = std.testing.allocator;
    const s = try describe(gpa, error.AlreadyExists, "a.txt");
    defer gpa.free(s);
    try std.testing.expectEqualStrings("“a.txt” already exists.", s);
    const t = try describe(gpa, error.OverwriteSelf, "x");
    defer gpa.free(t);
    try std.testing.expectEqualStrings("Cannot overwrite an item with itself.", t);
}
