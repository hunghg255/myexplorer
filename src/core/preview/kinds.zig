//! Extensions by what a preview does with them (VeloFiles' `inspect.rs`
//! tables, copied verbatim), the language ids of code, and file URLs.
const std = @import("std");

fn oneOf(ext: []const u8, comptime list: []const []const u8) bool {
    inline for (list) |e| if (std.mem.eql(u8, ext, e)) return true;
    return false;
}

/// `ext` lowercase without its dot ("" when the name has none).
pub fn extOf(buf: *[16]u8, name: []const u8) []const u8 {
    const base = basename(name);
    const dot = std.mem.findScalarLast(u8, base, '.') orelse return "";
    if (dot == 0) return "";
    const e = base[dot + 1 ..];
    if (e.len > buf.len) return "";
    return std.ascii.lowerString(buf, e);
}

/// The last part of a path (either separator).
pub fn basename(path: []const u8) []const u8 {
    const i = std.mem.findLastAny(u8, path, "/\\") orelse return path;
    return path[i + 1 ..];
}

/// The folder of a path (either separator), "" for a bare name.
pub fn dirname(path: []const u8) []const u8 {
    const i = std.mem.findLastAny(u8, path, "/\\") orelse return "";
    return if (i == 0) path[0..1] else path[0..i];
}

pub fn trimDot(ext: []const u8) []const u8 {
    return if (ext.len > 0 and ext[0] == '.') ext[1..] else ext;
}

pub fn isImage(ext: []const u8) bool {
    return oneOf(ext, &.{ "png", "jpg", "jpeg", "gif", "webp", "bmp", "ico" });
}

pub fn isVideo(ext: []const u8) bool {
    return oneOf(ext, &.{ "mp4", "mkv", "mov", "avi", "webm", "wmv", "m4v" });
}

pub fn isAudio(ext: []const u8) bool {
    return oneOf(ext, &.{ "mp3", "wav", "flac", "aac", "m4a", "ogg", "opus", "wma" });
}

pub fn isModel(ext: []const u8) bool {
    return oneOf(ext, &.{ "stl", "obj", "glb", "gltf", "3mf" });
}

pub fn isTable(ext: []const u8) bool {
    return oneOf(ext, &.{ "csv", "tsv", "xlsx" });
}

pub fn isMarkdown(ext: []const u8) bool {
    return oneOf(ext, &.{ "md", "mdx" });
}

/// Extensions shown as a summary card without reading their text.
pub fn isKnownBinary(ext: []const u8) bool {
    return oneOf(ext, &.{
        "zip", "7z",  "3mf",  "tar",   "tgz",  "bz2", "tbz2", "xz",  "txz",  "zst", "tzst",
        "rar", "gz",  "mp3",  "wav",   "flac", "aac", "m4a",  "ogg", "opus", "wma", "mp4",
        "mkv", "mov", "avi",  "webm",  "wmv",  "m4v", "exe",  "msi", "dll",  "so",  "dylib",
        "app", "bin", "deb",  "rpm",   "pdf",  "doc", "docx", "xls", "xlsx", "ppt", "pptx",
        "ttf", "otf", "woff", "woff2",
    });
}

/// VeloFiles' `language_for_ext`: "" for plain text.
pub fn languageForExt(ext: []const u8) []const u8 {
    const Pair = struct { []const u8, []const u8 };
    const table = [_]Pair{
        .{ "rs", "rust" },        .{ "ts", "typescript" },  .{ "tsx", "tsx" },        .{ "js", "javascript" },
        .{ "mjs", "javascript" }, .{ "cjs", "javascript" }, .{ "jsx", "jsx" },        .{ "py", "python" },
        .{ "go", "go" },          .{ "c", "c" },            .{ "h", "c" },            .{ "cc", "cpp" },
        .{ "cpp", "cpp" },        .{ "hpp", "cpp" },        .{ "java", "java" },      .{ "cs", "csharp" },
        .{ "swift", "swift" },    .{ "kt", "kotlin" },      .{ "rb", "ruby" },        .{ "php", "php" },
        .{ "json", "json" },      .{ "toml", "toml" },      .{ "yaml", "yaml" },      .{ "yml", "yaml" },
        .{ "xml", "xml" },        .{ "svg", "xml" },        .{ "html", "html" },      .{ "htm", "html" },
        .{ "css", "css" },        .{ "scss", "scss" },      .{ "sql", "sql" },        .{ "sh", "shell" },
        .{ "bash", "shell" },     .{ "zsh", "shell" },      .{ "ps1", "powershell" }, .{ "bat", "batch" },
        .{ "cmd", "batch" },      .{ "ini", "ini" },        .{ "cfg", "ini" },        .{ "conf", "ini" },
        .{ "env", "ini" },        .{ "md", "markdown" },    .{ "mdx", "markdown" },
        // Beyond VeloFiles' table: languages myzig's highlighter knows.
          .{ "zig", "zig" },
        .{ "zon", "zig" },        .{ "lua", "lua" },        .{ "model", "xml" },      .{ "rels", "xml" },
        .{ "vue", "html" },       .{ "diff", "diff" },      .{ "patch", "diff" },
    };
    for (table) |p| if (std.mem.eql(u8, ext, p[0])) return p[1];
    return "";
}

/// VeloFiles' `path_to_file_url`: `\` to `/`, each segment percent-encoded
/// (unreserved and `!'()*` kept, a drive `C:` kept), `file:///` before.
pub fn fileUrl(gpa: std.mem.Allocator, path: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, if (path.len > 0 and (path[0] == '/' or path[0] == '\\')) "file://" else "file:///");
    var it = std.mem.splitAny(u8, path, "/\\");
    var first = true;
    while (it.next()) |seg| {
        if (!first) try out.append(gpa, '/');
        first = false;
        if (seg.len == 2 and std.ascii.isAlphabetic(seg[0]) and seg[1] == ':') {
            try out.appendSlice(gpa, seg);
            continue;
        }
        for (seg) |b| {
            if (std.ascii.isAlphanumeric(b) or std.mem.findScalar(u8, "-_.~!'()*", b) != null) {
                try out.append(gpa, b);
            } else {
                try out.print(gpa, "%{X:0>2}", .{b});
            }
        }
    }
    return out.toOwnedSlice(gpa);
}

/// The local path of a `file://` URL (percent-decoded; Windows separators
/// on Windows), or null for other URLs.
pub fn pathFromFileUrl(gpa: std.mem.Allocator, url: []const u8) !?[]u8 {
    if (!std.ascii.startsWithIgnoreCase(url, "file://")) return null;
    var rest = url[7..];
    // file:///C:/x -> C:/x ; file:///home/x -> /home/x
    if (rest.len >= 3 and rest[0] == '/' and std.ascii.isAlphabetic(rest[1]) and rest[2] == ':') rest = rest[1..];
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        var b = rest[i];
        if (b == '%' and i + 2 < rest.len) {
            if (std.fmt.parseInt(u8, rest[i + 1 .. i + 3], 16)) |v| {
                b = v;
                i += 2;
            } else |_| {}
        }
        if (b == '/' and @import("builtin").os.tag == .windows) b = '\\';
        try out.append(gpa, b);
    }
    return try out.toOwnedSlice(gpa);
}

const t = std.testing;

test "extension tables" {
    var b: [16]u8 = undefined;
    try t.expectEqualStrings("png", extOf(&b, "C:\\x\\Photo.PNG"));
    try t.expectEqualStrings("", extOf(&b, "/home/.bashrc"));
    try t.expect(isImage("ico") and isVideo("m4v") and isAudio("opus") and isKnownBinary("woff2"));
    try t.expectEqualStrings("rust", languageForExt("rs"));
    try t.expectEqualStrings("shell", languageForExt("zsh"));
    try t.expectEqualStrings("", languageForExt("txt"));
    try t.expectEqualStrings("b.txt", basename("a/b.txt"));
    try t.expectEqualStrings("C:\\a", dirname("C:\\a\\b.txt"));
}

test "file URLs both ways" {
    const u = try fileUrl(t.allocator, "C:\\Users\\Ann Lee\\a#1.png");
    defer t.allocator.free(u);
    try t.expectEqualStrings("file:///C:/Users/Ann%20Lee/a%231.png", u);
    const v = try fileUrl(t.allocator, "/tmp/x(1).md");
    defer t.allocator.free(v);
    try t.expectEqualStrings("file:///tmp/x(1).md", v);
    const p = (try pathFromFileUrl(t.allocator, v)).?;
    defer t.allocator.free(p);
    try t.expectEqualStrings(if (@import("builtin").os.tag == .windows) "\\tmp\\x(1).md" else "/tmp/x(1).md", p);
    try t.expect((try pathFromFileUrl(t.allocator, "https://x")) == null);
}
