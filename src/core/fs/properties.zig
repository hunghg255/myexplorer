//! The Properties dialog's data (VeloFiles' properties.rs): metadata with
//! recursive totals for folders, and a file's SHA-256.
const std = @import("std");
const types = @import("types.zig");
const paths = @import("paths.zig");
const kinds = @import("kinds.zig");
const list = @import("list.zig");
const folder_size = @import("folder_size.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;

/// Properties of `path`; folders are walked (links not followed). Strings
/// are allocated in `arena`. Slow for big folders: run it on a worker.
pub fn inspectProperties(arena: Allocator, io: Io, path: []const u8) !types.EntryProperties {
    const meta = list.metadata(arena, io, path) orelse return error.FileNotFound;
    const base = paths.baseName(path);
    const name = if (base.len == 0) path else base;
    const totals: folder_size.Totals = if (meta.is_dir)
        (try folder_size.walk(arena, io, path, null)).?
    else
        .{ .bytes = meta.size, .file_count = 1 };
    return .{
        .name = try arena.dupe(u8, name),
        .path = try arena.dupe(u8, path),
        .parent_path = try arena.dupe(u8, paths.parentDir(path) orelse ""),
        .is_dir = meta.is_dir,
        .is_readonly = meta.readonly,
        .is_hidden = kinds.isHidden(name, meta.attributes),
        .total_bytes = totals.bytes,
        .file_count = totals.file_count,
        .folder_count = totals.folder_count,
        .created_ms = meta.created_ms,
        .modified_ms = meta.modified_ms,
    };
}

pub const Sha256Hex = [64]u8;

/// The lowercase hex SHA-256 of the file at `path`, read 64 KiB at a time.
pub fn computeSha256(io: Io, path: []const u8) !Sha256Hex {
    var file = try Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var hasher: std.crypto.hash.sha2.Sha256 = .init(.{});
    var buf: [64 * 1024]u8 = undefined;
    var offset: u64 = 0;
    while (true) {
        const n = try file.readPositional(io, &.{&buf}, offset);
        if (n == 0) break;
        hasher.update(buf[0..n]);
        offset += n;
    }
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    return std.fmt.bytesToHex(digest, .lower);
}
