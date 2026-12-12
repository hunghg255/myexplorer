//! Toast text in the user's language: VeloFiles' `localizeNativeError`.
//! Core returns English sentences (`fs.message`, `archive.describe`) and
//! sometimes bare error names; `localize` maps both to `nativeErrors.*`
//! so a toast never shows "OpenFailed" or untranslated English.
const std = @import("std");
const L = @import("../i18n/i18n.zig").L;
const N = L.nativeErrors;
const Allocator = std.mem.Allocator;

const password_required = "ARCHIVE_PASSWORD_REQUIRED:";
const invalid_password = "ARCHIVE_INVALID_PASSWORD:";

/// Whole sentences core produces, and their keys.
const sentences = .{
    .{ "Name cannot be empty.", .nameEmpty },
    .{ "Invalid name.", .invalidName },
    .{ "Name cannot contain path separators.", .pathSeparators },
    .{ "Archive name cannot contain path separators.", .pathSeparators },
    .{ "Name cannot contain invalid characters (\\ / : * ? \" < > |).", .invalidChars },
    .{ "Name cannot end with a space or period.", .trailingDotOrSpace },
    .{ "Cannot rename a root directory.", .cannotRenameRoot },
    .{ "The name is a reserved device name.", .invalidName },
    .{ "An item with this name already exists.", .nameTaken },
    .{ "Cannot transfer a folder into itself.", .intoItself },
    .{ "Cannot overwrite an item with itself.", .overwriteSelf },
    .{ "The item no longer exists.", .itemGone },
    .{ "Cancelled.", .cancelled },
    .{ "Not supported on this system.", .unsupported },
    .{ "The system cannot find the file specified.", .fileNotFound },
    .{ "Access is denied.", .accessDenied },
    .{ "Not a directory.", .notDir },
    .{ "Is a directory.", .isDir },
    .{ "The directory is not empty.", .dirNotEmpty },
    .{ "There is not enough space on the disk.", .noSpace },
    .{ "The file name is too long.", .nameTooLong },
    .{ "The path is invalid.", .invalidPath },
    .{ "The file is in use by another process.", .fileBusy },
    .{ "The file system is read-only.", .readOnlyFs },
    .{ "The item is on another drive.", .crossDevice },
    .{ "The network path was not found.", .networkNotFound },
    .{ "Out of memory.", .outOfMemory },
    .{ "Too many levels of symbolic links.", .symlinkLoop },
    .{ "Blocked unsafe path in archive.", .unsafeArchivePath },
    .{ "Unsupported archive format.", .unsupportedArchive },
    .{ "The archive uses a compression method that is not supported.", .unsupportedMethod },
    .{ "The archive is damaged or not a valid archive.", .corruptArchive },
    .{ "The system archive tool failed.", .toolFailed },
};

/// `prefix “name” suffix` sentences with one name.
const named = .{
    .{ "“", "” already exists.", .alreadyExists },
    .{ "“", "” is a reserved device name.", .reservedDeviceName },
    .{ "Destination “", "” already exists.", .destAlreadyExists },
    .{ "“", "” no longer exists.", .noLongerExists },
    .{ "“", "” does not exist.", .doesNotExist },
    .{ "Folder “", "” does not exist.", .folderNotExist },
    .{ "Destination folder “", "” does not exist.", .destFolderNotExist },
    .{ "Destination “", "” is not a directory.", .destNotDir },
    .{ "Image “", "” does not exist.", .imageNotExist },
    .{ "Archive “", "” does not exist.", .archiveNotFound },
};

/// `prefix: {error}` sentences.
const with_error = .{
    .{ "Could not rename: ", .renameFailed },
    .{ "Could not create folder: ", .createFolderFailed },
    .{ "Could not create directory: ", .createFolderFailed },
    .{ "Could not create file: ", .createFileFailed },
    .{ "Could not read file: ", .readFailed },
    .{ "Could not write file: ", .writeFailed },
};

/// Error names (`@errorName`) with their own message.
const names = .{
    .{ "AccessDenied", .accessDenied },
    .{ "PermissionDenied", .accessDenied },
    .{ "FileNotFound", .fileNotFound },
    .{ "NotFound", .fileNotFound },
    .{ "FileBusy", .fileBusy },
    .{ "DeviceBusy", .fileBusy },
    .{ "NoSpaceLeft", .noSpace },
    .{ "DiskQuota", .noSpace },
    .{ "NameTooLong", .nameTooLong },
    .{ "BadPathName", .invalidPath },
    .{ "InvalidUtf8", .invalidPath },
    .{ "InvalidWtf8", .invalidPath },
    .{ "ReadOnlyFileSystem", .readOnlyFs },
    .{ "CrossDevice", .crossDevice },
    .{ "NetworkNotFound", .networkNotFound },
    .{ "OutOfMemory", .outOfMemory },
    .{ "NotDir", .notDir },
    .{ "IsDir", .isDir },
    .{ "DirNotEmpty", .dirNotEmpty },
    .{ "Unsupported", .unsupported },
    .{ "Cancelled", .cancelled },
    .{ "Canceled", .cancelled },
    .{ "SymLinkLoop", .symlinkLoop },
    .{ "UnsafePath", .unsafeArchivePath },
    .{ "UnsupportedFormat", .unsupportedArchive },
    .{ "CorruptArchive", .corruptArchive },
    .{ "PasswordRequired", .archivePasswordRequired },
    .{ "InvalidPassword", .archiveInvalidPassword },
};

/// An identifier such as `OpenFailed`: no spaces, letters and digits only.
pub fn isErrorName(s: []const u8) bool {
    if (s.len == 0 or !std.ascii.isUpper(s[0])) return false;
    for (s) |ch| if (!std.ascii.isAlphanumeric(ch)) return false;
    return true;
}

/// `raw` in the shown language (caller frees). Unknown sentences pass
/// through; unknown error names become a generic message.
pub fn localize(gpa: Allocator, raw_in: []const u8) Allocator.Error![]u8 {
    const raw = std.mem.trim(u8, raw_in, " \t\r\n");
    if (std.mem.startsWith(u8, raw, password_required)) return gpa.dupe(u8, N.text(.archivePasswordRequired));
    if (std.mem.startsWith(u8, raw, invalid_password)) return gpa.dupe(u8, N.text(.archiveInvalidPassword));
    inline for (sentences) |s| if (std.mem.eql(u8, raw, s[0])) return gpa.dupe(u8, N.text(s[1]));
    inline for (named) |s| {
        if (raw.len > s[0].len + s[1].len and std.mem.startsWith(u8, raw, s[0]) and std.mem.endsWith(u8, raw, s[1])) {
            const name = raw[s[0].len .. raw.len - s[1].len];
            if (std.mem.indexOf(u8, name, "“") == null) return N.alloc(gpa, s[2], .{ .name = name });
        }
    }
    inline for (with_error) |s| if (std.mem.startsWith(u8, raw, s[0])) {
        const inner = try localize(gpa, raw[s[0].len..]);
        defer gpa.free(inner);
        return N.alloc(gpa, s[1], .{ .@"error" = inner });
    };
    if (isErrorName(raw)) return gpa.dupe(u8, nameText(raw));
    return gpa.dupe(u8, raw);
}

/// The message for an error name; never the name itself.
pub fn nameText(name: []const u8) []const u8 {
    inline for (names) |n| if (std.mem.eql(u8, name, n[0])) return N.text(n[1]);
    return N.text(.operationFailed);
}

/// `s` for display: an error name becomes its message; text stays.
pub fn shown(s: []const u8) []const u8 {
    return if (isErrorName(s)) nameText(s) else s;
}

/// The message for `err`, in the shown language, never its name.
pub fn errorText(err: anyerror) []const u8 {
    return nameText(@errorName(err));
}

/// "Could not open “name”." (caller frees).
pub fn openFailed(gpa: Allocator, name: []const u8) Allocator.Error![]u8 {
    return N.alloc(gpa, .openFailed, .{ .name = name });
}

test "localize maps core sentences, names and error names" {
    const gpa = std.testing.allocator;
    const cases = [_][2][]const u8{
        .{ "Access is denied.", "Access is denied." },
        .{ "“a.txt” already exists.", "“a.txt” already exists." },
        .{ "Destination folder “x” does not exist.", "Destination folder “x” does not exist." },
        .{ "Could not rename: Access is denied.", "Could not rename: Access is denied." },
        .{ "OpenFailed", "The operation could not be completed." },
        .{ "AccessDenied", "Access is denied." },
        .{ "ARCHIVE_PASSWORD_REQUIRED: This ZIP archive is encrypted.", "This archive is encrypted and requires a password." },
        .{ "Something custom happened.", "Something custom happened." },
    };
    for (cases) |cs| {
        const s = try localize(gpa, cs[0]);
        defer gpa.free(s);
        try std.testing.expectEqualStrings(cs[1], s);
    }
}

test "error names never reach the user" {
    try std.testing.expect(isErrorName("OpenFailed"));
    try std.testing.expect(!isErrorName("Open failed"));
    try std.testing.expect(!isErrorName("“x” already exists."));
    try std.testing.expectEqualStrings("Access is denied.", errorText(error.AccessDenied));
    try std.testing.expectEqualStrings("The operation could not be completed.", errorText(error.OpenFailed));
    const gpa = std.testing.allocator;
    const s = try openFailed(gpa, "a.txt");
    defer gpa.free(s);
    try std.testing.expectEqualStrings("Could not open “a.txt”.", s);
}

test "zh catalog" {
    const gpa = std.testing.allocator;
    const s = try N.allocIn(gpa, "zh", .openFailed, .{ .name = "a" });
    defer gpa.free(s);
    try std.testing.expectEqualStrings("无法打开“a”。", s);
}
