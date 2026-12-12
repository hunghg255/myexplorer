//! Public result types of core/disktree. Strings are allocated in the
//! caller's arena (see `DiskTree.inspectNode`); numbers stay u64.
const std = @import("std");

pub const category_count = 6;
pub const folder_cat_idx: u8 = 6;

/// File categories (`folder` is for directories only).
pub const Category = enum(u8) {
    media,
    code,
    archive,
    document,
    app,
    other,
    folder,

    pub fn key(c: Category) []const u8 {
        return @tagName(c);
    }

    pub fn label(c: Category) []const u8 {
        return switch (c) {
            .folder => "Folders",
            .media => "Media",
            .code => "Code",
            .archive => "Archives",
            .document => "Documents",
            .app => "Apps & Binaries",
            .other => "Other",
        };
    }

    /// Parses a filter ("media", "code", ... "other"); null for anything else.
    pub fn parse(s: []const u8) ?Category {
        var buf: [16]u8 = undefined;
        const t = std.mem.trim(u8, s, " \t\r\n");
        if (t.len == 0 or t.len > buf.len) return null;
        const lower = std.ascii.lowerString(&buf, t);
        const c = std.meta.stringToEnum(Category, lower) orelse return null;
        return if (c == .folder) null else c;
    }

    /// Category of a file by its lowercase extension (no dot).
    pub fn fromExtension(ext: []const u8) Category {
        const table = .{
            .{ .media, "mp4 mkv mov avi webm wmv m4v flv mp3 wav flac aac m4a ogg opus wma png jpg jpeg gif webp bmp svg ico heic avif tif tiff raw psd" },
            .{ .code, "rs ts tsx js jsx mjs cjs py go c cc cpp h hpp java cs swift kt rb php json toml yaml yml xml html css scss sql sh ps1 bat cmd lock wasm" },
            .{ .archive, "zip 7z rar tar gz tgz bz2 xz zst iso cab vhd vhdx vmdk 3mf" },
            .{ .document, "pdf doc docx xls xlsx ppt pptx md txt rtf csv tsv epub log odt" },
            .{ .app, "exe msi dll sys so dylib app pdb lib rlib bin" },
        };
        if (ext.len == 0) return .other;
        inline for (table) |row| {
            var it = std.mem.tokenizeScalar(u8, row[1], ' ');
            while (it.next()) |e| if (std.mem.eql(u8, e, ext)) return row[0];
        }
        return .other;
    }

    /// Category of the file `name` (extension lowercased here).
    pub fn ofName(name: []const u8) Category {
        const ext = std.fs.path.extension(name);
        if (ext.len < 2 or ext.len > 12) return .other;
        var buf: [12]u8 = undefined;
        return fromExtension(std.ascii.lowerString(&buf, ext[1..]));
    }
};

pub const Metric = enum {
    size,
    files,

    pub fn parse(s: []const u8) Metric {
        return if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, s, " \t"), "files")) .files else .size;
    }
};

pub const Sort = enum {
    metric,
    oldest,
    newest,

    pub fn parse(s: []const u8) Sort {
        const t = std.mem.trim(u8, s, " \t");
        if (std.ascii.eqlIgnoreCase(t, "oldest")) return .oldest;
        if (std.ascii.eqlIgnoreCase(t, "newest")) return .newest;
        return .metric;
    }
};

pub const ScanState = enum { scanning, done, cancelled, failed };

pub const ScanProgress = struct {
    scan_id: u32,
    state: ScanState,
    root_path: []const u8 = "",
    scanned_files: u64 = 0,
    scanned_dirs: u64 = 0,
    scanned_bytes: u64 = 0,
    skipped_errors: u64 = 0,
    elapsed_ms: u64 = 0,
    /// Set when `state == .failed`.
    error_message: ?[]const u8 = null,
};

pub const ScanOptions = struct {
    include_hidden: bool = false,
    /// Apparent (logical) size instead of on-disk size.
    apparent_size: bool = false,
    /// 0 = auto (`clamp(cpus / 4, 2, 4)`), else `clamp(workers, 1, cpus)`.
    workers: u32 = 0,
};

pub const Breadcrumb = struct { path: []const u8, name: []const u8, total_bytes: u64 };

pub const ChildItem = struct {
    path: []const u8,
    name: []const u8,
    is_dir: bool,
    size: u64,
    file_count: u64,
    dir_count: u64,
    share_of_parent: f64,
    share_of_root: f64,
    category: Category,
    modified_secs: u64,
};

pub const TreemapItem = struct {
    id: []const u8,
    /// "" = top level.
    parent: []const u8,
    name: []const u8,
    path: []const u8,
    /// "" = not drillable.
    drill_path: []const u8,
    /// Leaf weight (the group's own weight on groups).
    value: u64,
    total_bytes: u64,
    is_dir: bool,
    category: Category,
    file_count: u64,
    is_other: bool,
    modified_secs: u64,
};

pub const CategoryBreakdown = struct {
    category: Category,
    label: []const u8,
    bytes: u64,
    file_count: u64,
    share: f64,
};

pub const LargestFile = struct {
    path: []const u8,
    name: []const u8,
    parent_path: []const u8,
    size: u64,
    category: Category,
    modified_secs: u64,
};

pub const CrowdedFolder = struct {
    path: []const u8,
    name: []const u8,
    parent_path: []const u8,
    direct_files: u64,
    total_files: u64,
    size: u64,
    modified_secs: u64,
};

pub const NodeView = struct {
    scan_id: u32,
    path: []const u8,
    name: []const u8,
    total_bytes: u64,
    file_count: u64,
    dir_count: u64,
    share_of_root: f64,
    breadcrumbs: []const Breadcrumb,
    children: []const ChildItem,
    total_children_count: u32,
    treemap_nodes: []const TreemapItem,
    categories: []const CategoryBreakdown,
    largest_files: []const LargestFile,
    crowded_folders: []const CrowdedFolder,
};

pub const SearchResult = struct {
    items: []const LargestFile,
    total_matches: u64,
    total_bytes: u64,
};

pub const Error = error{
    EmptyRoot,
    /// "Scan session was not found."
    ScanNotFound,
    /// "Scan results are not ready yet."
    NotReady,
    /// The path is not in the scan ("Path is not in this scan.").
    PathNotInScan,
};

pub fn message(err: anyerror) []const u8 {
    return switch (err) {
        error.EmptyRoot => "Root path cannot be empty.",
        error.ScanNotFound => "Scan session was not found.",
        error.NotReady => "Scan results are not ready yet.",
        error.PathNotInScan => "The path is not in this scan.",
        else => "Disk scan failed.",
    };
}

test "category classification and parsing" {
    try std.testing.expectEqual(Category.media, Category.ofName("a.PNG"));
    try std.testing.expectEqual(Category.code, Category.ofName("main.rs"));
    try std.testing.expectEqual(Category.archive, Category.ofName("x.tar.gz"));
    try std.testing.expectEqual(Category.document, Category.ofName("notes.md"));
    try std.testing.expectEqual(Category.app, Category.ofName("a.dll"));
    try std.testing.expectEqual(Category.other, Category.ofName("noext"));
    try std.testing.expectEqual(Category.other, Category.ofName(".hidden"));
    try std.testing.expectEqual(@as(?Category, .code), Category.parse(" Code "));
    try std.testing.expectEqual(@as(?Category, null), Category.parse("folder"));
    try std.testing.expectEqual(Metric.files, Metric.parse("FILES"));
    try std.testing.expectEqual(Sort.oldest, Sort.parse("oldest"));
}
