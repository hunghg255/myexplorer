//! Zip packages previews look inside (XLSX workbooks, 3MF prints) through
//! core/archive: parts by name, every entry, and the 3MF inspector's
//! summary (VeloFiles' `inspect_3mf_summary`, `extract_3mf_thumbnail`).
const std = @import("std");
const archive = @import("../archive/archive.zig");
const fs_types = @import("../fs/types.zig");
const xml = @import("xml.zig");
const kinds = @import("kinds.zig");
const Parts = @import("xlsx.zig").Parts;
const ThreeMfSummary = @import("types.zig").ThreeMfSummary;

const Io = std.Io;
const Allocator = std.mem.Allocator;

/// Parts of the archive at `path`, read through `archives`.
pub const Package = struct {
    archives: *archive.Archives,
    path: []const u8,
    password: ?[]const u8 = null,

    pub fn parts(p: *Package) Parts {
        return .{ .ctx = p, .read = read };
    }

    fn read(ctx: *anyopaque, arena: Allocator, name: []const u8, limit: usize) anyerror!?[]const u8 {
        const p: *Package = @ptrCast(@alignCast(ctx));
        const e = p.archives.readEntry(p.path, name, limit, p.password) catch |err| switch (err) {
            error.EntryNotFound => return null,
            else => return err,
        };
        defer p.archives.gpa.free(e.data);
        if (e.is_dir) return null;
        return try arena.dupe(u8, e.data);
    }
};

pub const Entry = struct { name: []const u8, size: u64, is_dir: bool };

/// Every entry of the archive (`/`-separated names), in `arena`.
pub fn listAll(arena: Allocator, archives: *archive.Archives, path: []const u8, password: ?[]const u8) ![]Entry {
    var out: std.ArrayList(Entry) = .empty;
    try walk(arena, archives, path, "", password, &out, 0);
    return out.items;
}

fn walk(arena: Allocator, archives: *archive.Archives, path: []const u8, dir: []const u8, password: ?[]const u8, out: *std.ArrayList(Entry), depth: usize) !void {
    if (depth > 32) return;
    var listing = try archives.listArchiveDir(path, dir, password);
    defer listing.deinit();
    for (listing.entries) |e| {
        const name = if (dir.len == 0) try arena.dupe(u8, e.name) else try std.mem.concat(arena, u8, &.{ dir, "/", e.name });
        try out.append(arena, .{ .name = name, .size = e.size, .is_dir = e.is_dir });
        if (e.is_dir) try walk(arena, archives, path, name, password, out, depth + 1);
    }
}

/// The embedded thumbnail's entry name, VeloFiles' candidates in order.
pub fn thumbnailEntry(entries: []const Entry) ?[]const u8 {
    for ([_][]const u8{ "metadata/thumbnail.png", "metadata/plate_1.png", "metadata/top_1.png" }) |want| {
        for (entries) |e| if (!e.is_dir and std.ascii.eqlIgnoreCase(e.name, want)) return e.name;
    }
    for (entries) |e| {
        if (e.is_dir or !std.ascii.endsWithIgnoreCase(e.name, ".png")) continue;
        if (std.ascii.findIgnoreCase(e.name, "thumbnail") != null or std.ascii.findIgnoreCase(e.name, "plate_") != null) return e.name;
    }
    return null;
}

/// The PNG bytes of a 3MF's thumbnail (in `arena`), or "".
pub fn thumbnail(arena: Allocator, archives: *archive.Archives, path: []const u8, entries: []const Entry) ![]const u8 {
    const name = thumbnailEntry(entries) orelse return "";
    var pkg: Package = .{ .archives = archives, .path = path };
    return (try Package.read(&pkg, arena, name, 16 << 20)) orelse "";
}

/// `<metadata name="Title">...</metadata>` (case-insensitive name).
pub fn metadataValue(arena: Allocator, header: []const u8, wanted: []const u8) ![]const u8 {
    var s = xml.Scanner.init(header);
    while (s.next()) |tok| switch (tok) {
        .open => |o| if (std.mem.eql(u8, o.local(), "metadata") and !o.self_closing) {
            const name = o.attr("name") orelse continue;
            if (!std.ascii.eqlIgnoreCase(xml.localName(name), wanted)) continue;
            const txt = switch (s.next() orelse return "") {
                .text => |x| x,
                else => return "",
            };
            return xml.decode(arena, std.mem.trim(u8, txt, " \t\r\n"));
        },
        else => {},
    };
    return "";
}

pub fn summary3mf(arena: Allocator, archives: *archive.Archives, path: []const u8) !ThreeMfSummary {
    const entries = try listAll(arena, archives, path, null);
    var s: ThreeMfSummary = .{ .total_entries = @intCast(entries.len) };
    var model_entry: ?[]const u8 = null;
    var slice_config: ?[]const u8 = null;
    for (entries) |e| {
        var buf: [512]u8 = undefined;
        if (e.name.len > buf.len) continue;
        const lower = std.ascii.lowerString(&buf, e.name);
        if (std.mem.eql(u8, lower, "3d") or std.mem.startsWith(u8, lower, "3d/")) s.has_models_dir = true;
        if (std.mem.eql(u8, lower, "metadata") or std.mem.startsWith(u8, lower, "metadata/")) s.has_metadata_dir = true;
        if (e.is_dir) continue;
        s.total_uncompressed_bytes += e.size;
        var eb: [16]u8 = undefined;
        if (std.mem.endsWith(u8, lower, ".model")) {
            s.model_count += 1;
            if (model_entry == null or std.mem.eql(u8, lower, "3d/3dmodel.model")) model_entry = e.name;
        } else if (std.mem.endsWith(u8, lower, ".gcode")) {
            s.gcode_count += 1;
        } else if (kinds.isImage(kinds.extOf(&eb, lower))) s.image_count += 1;
        if (std.mem.eql(u8, lower, "metadata/slice_info.config")) slice_config = e.name;
    }
    var pkg: Package = .{ .archives = archives, .path = path };
    if (model_entry) |m| if (try Package.read(&pkg, arena, m, 64 * 1024)) |head| {
        const cut = std.ascii.findIgnoreCase(head, "<resources") orelse std.ascii.findIgnoreCase(head, "<mesh") orelse head.len;
        s.title = try metadataValue(arena, head[0..cut], "Title");
        s.designer = try metadataValue(arena, head[0..cut], "Designer");
        s.application = try metadataValue(arena, head[0..cut], "Application");
    };
    if (s.application.len == 0) if (slice_config) |cfg| if (try Package.read(&pkg, arena, cfg, 16 * 1024)) |text| {
        var lines = std.mem.splitScalar(u8, text, '\n');
        var n: usize = 0;
        while (lines.next()) |line| : (n += 1) {
            if (n >= 40) break;
            if (std.mem.find(u8, line, "BambuStudio") != null) {
                s.application = "Bambu Studio";
                break;
            } else if (std.mem.find(u8, line, "OrcaSlicer") != null) {
                s.application = "OrcaSlicer";
                break;
            } else if (std.mem.find(u8, line, "PrusaSlicer") != null) {
                s.application = "PrusaSlicer";
                break;
            }
        }
    };
    s.thumbnail_png = try thumbnail(arena, archives, path, entries);
    return s;
}

/// Splits `archive://<archive>|<inner>` (VeloFiles' parseArchiveViewPath).
pub fn splitArchivePath(path: []const u8) ?struct { archive: []const u8, inner: []const u8 } {
    if (!std.mem.startsWith(u8, path, fs_types.virtual.archive)) return null;
    const rest = path[fs_types.virtual.archive.len..];
    const sep = std.mem.findScalar(u8, rest, fs_types.virtual.archive_sep) orelse return .{ .archive = rest, .inner = "" };
    return .{ .archive = rest[0..sep], .inner = rest[sep + 1 ..] };
}

test "archive view paths and thumbnail candidates" {
    const t = std.testing;
    const s = splitArchivePath("archive://C:\\a.zip|docs/r.md").?;
    try t.expectEqualStrings("C:\\a.zip", s.archive);
    try t.expectEqualStrings("docs/r.md", s.inner);
    try t.expect(splitArchivePath("C:\\x") == null);
    const entries = [_]Entry{ .{ .name = "Metadata/plate_2.png", .size = 1, .is_dir = false }, .{ .name = "Metadata/top_1.png", .size = 1, .is_dir = false } };
    try t.expectEqualStrings("Metadata/top_1.png", thumbnailEntry(&entries).?);
    try t.expectEqualStrings("Metadata/plate_2.png", thumbnailEntry(entries[0..1]).?);
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    try t.expectEqualStrings("Benchy & co", try metadataValue(arena.allocator(), "<model><metadata name=\"Title\">Benchy &amp; co</metadata>", "title"));
}
