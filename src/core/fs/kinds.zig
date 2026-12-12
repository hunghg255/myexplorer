//! What an entry is: its kind by extension, its lowercase extension, and
//! whether it is hidden (VeloFiles' `classify_kind` and hidden rules).
const std = @import("std");
const types = @import("types.zig");

pub const FileKind = types.FileKind;

/// FILE_ATTRIBUTE_HIDDEN and FILE_ATTRIBUTE_SYSTEM (Windows).
pub const attr_hidden: u32 = 0x2;
pub const attr_system: u32 = 0x4;

fn oneOf(ext: []const u8, comptime list: []const []const u8) bool {
    inline for (list) |e| if (std.mem.eql(u8, ext, e)) return true;
    return false;
}

/// The kind of an entry from its lowercase extension (without the dot).
pub fn classifyKind(is_dir: bool, ext: []const u8) FileKind {
    if (is_dir) return .folder;
    if (oneOf(ext, &.{ "png", "jpg", "jpeg", "gif", "webp", "svg", "bmp", "ico", "heic", "avif" })) return .image;
    if (oneOf(ext, &.{
        "rs",   "ts",   "tsx",  "js",   "jsx",  "mjs", "cjs",   "py",  "go",  "c",    "cc",   "cpp",
        "h",    "hpp",  "java", "cs",   "swift", "kt", "rb",    "php", "json", "toml", "yaml", "yml",
        "xml",  "html", "css",  "scss", "sql",  "sh",  "ps1",   "bat", "cmd", "lock", "ini",  "cfg",
    })) return .code;
    if (oneOf(ext, &.{ "md", "txt", "pdf", "doc", "docx", "rtf", "odt", "xls", "xlsx", "csv", "ppt", "pptx", "log" })) return .document;
    if (oneOf(ext, &.{ "zip", "tar", "gz", "tgz", "bz2", "xz", "7z", "rar", "zst" })) return .archive;
    if (oneOf(ext, &.{ "mp3", "wav", "flac", "aac", "m4a", "ogg", "opus" })) return .audio;
    if (oneOf(ext, &.{ "mp4", "mkv", "mov", "avi", "webm", "wmv", "m4v" })) return .video;
    if (oneOf(ext, &.{ "exe", "msi", "dll", "so", "dylib", "app", "bin", "deb", "rpm" })) return .executable;
    return .file;
}

/// The extension of `name` without the dot, as Rust's `Path::extension`
/// sees it ("" for none and for dotfiles like `.bashrc`).
pub fn rawExtension(name: []const u8) []const u8 {
    const ext = std.fs.path.extension(name);
    return if (ext.len > 0) ext[1..] else ext;
}

/// The lowercase extension of `name` in `buf` (truncated to fit).
pub fn lowerExtension(buf: []u8, name: []const u8) []const u8 {
    const ext = rawExtension(name);
    const n = @min(ext.len, buf.len);
    return std.ascii.lowerString(buf[0..n], ext[0..n]);
}

/// Hidden: a dot name, or the HIDDEN attribute (Windows; 0 elsewhere).
pub fn isHidden(name: []const u8, attributes: u32) bool {
    if (name.len > 0 and name[0] == '.') return true;
    return attributes & attr_hidden != 0;
}

/// Explorer's "protected operating system files": HIDDEN and SYSTEM both
/// set (desktop.ini, $RECYCLE.BIN, ...). Never listed, even with hidden on.
pub fn isProtectedSystem(attributes: u32) bool {
    const both = attr_hidden | attr_system;
    return attributes & both == both;
}

test "classifies common extensions" {
    try std.testing.expectEqual(FileKind.folder, classifyKind(true, "png"));
    try std.testing.expectEqual(FileKind.image, classifyKind(false, "png"));
    try std.testing.expectEqual(FileKind.image, classifyKind(false, "avif"));
    try std.testing.expectEqual(FileKind.code, classifyKind(false, "rs"));
    try std.testing.expectEqual(FileKind.code, classifyKind(false, "lock"));
    try std.testing.expectEqual(FileKind.document, classifyKind(false, "pdf"));
    try std.testing.expectEqual(FileKind.document, classifyKind(false, "log"));
    try std.testing.expectEqual(FileKind.archive, classifyKind(false, "7z"));
    try std.testing.expectEqual(FileKind.archive, classifyKind(false, "zst"));
    try std.testing.expectEqual(FileKind.audio, classifyKind(false, "opus"));
    try std.testing.expectEqual(FileKind.video, classifyKind(false, "m4v"));
    try std.testing.expectEqual(FileKind.executable, classifyKind(false, "exe"));
    try std.testing.expectEqual(FileKind.file, classifyKind(false, "zig"));
    try std.testing.expectEqual(FileKind.file, classifyKind(false, ""));
}

test "extensions follow Rust's Path::extension" {
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("png", lowerExtension(&buf, "Photo.PNG"));
    try std.testing.expectEqualStrings("gz", lowerExtension(&buf, "a.tar.gz"));
    try std.testing.expectEqualStrings("", lowerExtension(&buf, ".bashrc"));
    try std.testing.expectEqualStrings("png", lowerExtension(&buf, ".image.png"));
    try std.testing.expectEqualStrings("", lowerExtension(&buf, "Makefile"));
    try std.testing.expectEqualStrings("", lowerExtension(&buf, "keep."));
}

test "hidden and protected rules" {
    try std.testing.expect(isHidden(".git", 0));
    try std.testing.expect(isHidden("x", attr_hidden));
    try std.testing.expect(!isHidden("x", attr_system));
    try std.testing.expect(isProtectedSystem(attr_hidden | attr_system | 0x20));
    try std.testing.expect(!isProtectedSystem(attr_hidden));
    try std.testing.expect(!isProtectedSystem(attr_system));
}
