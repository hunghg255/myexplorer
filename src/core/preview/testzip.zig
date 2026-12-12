//! Stored (uncompressed) ZIP files for test fixtures: 3MF packages and
//! XLSX workbooks made in the tests themselves.
const std = @import("std");

const Allocator = std.mem.Allocator;

pub const File = struct { name: []const u8, data: []const u8 };

/// A ZIP of `files`, owned by `gpa`.
pub fn build(gpa: Allocator, files: []const File) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var central: std.ArrayList(u8) = .empty;
    defer central.deinit(gpa);
    for (files) |f| {
        const offset: u32 = @intCast(out.items.len);
        const crc = std.hash.Crc32.hash(f.data);
        try header(gpa, &out, 0x04034b50, &.{}, f, crc);
        try out.appendSlice(gpa, f.name);
        try out.appendSlice(gpa, f.data);
        try header(gpa, &central, 0x02014b50, &.{ 20, 0 }, f, crc);
        // comment len, disk, internal attrs, external attrs, offset
        try put(gpa, &central, u16, 0);
        try put(gpa, &central, u16, 0);
        try put(gpa, &central, u16, 0);
        try put(gpa, &central, u32, 0);
        try put(gpa, &central, u32, offset);
        try central.appendSlice(gpa, f.name);
    }
    const cd_at: u32 = @intCast(out.items.len);
    try out.appendSlice(gpa, central.items);
    try put(gpa, &out, u32, 0x06054b50);
    try put(gpa, &out, u16, 0);
    try put(gpa, &out, u16, 0);
    try put(gpa, &out, u16, @intCast(files.len));
    try put(gpa, &out, u16, @intCast(files.len));
    try put(gpa, &out, u32, @intCast(central.items.len));
    try put(gpa, &out, u32, cd_at);
    try put(gpa, &out, u16, 0);
    return out.toOwnedSlice(gpa);
}

fn put(gpa: Allocator, out: *std.ArrayList(u8), comptime T: type, v: T) !void {
    var b: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &b, v, .little);
    try out.appendSlice(gpa, &b);
}

fn header(gpa: Allocator, out: *std.ArrayList(u8), sig: u32, made_by: []const u8, f: File, crc: u32) !void {
    try put(gpa, out, u32, sig);
    try out.appendSlice(gpa, made_by);
    try put(gpa, out, u16, 20); // version needed
    try put(gpa, out, u16, 0x0800); // UTF-8 names
    try put(gpa, out, u16, 0); // stored
    try put(gpa, out, u16, 0); // time
    try put(gpa, out, u16, 0x21); // date
    try put(gpa, out, u32, crc);
    try put(gpa, out, u32, @intCast(f.data.len));
    try put(gpa, out, u32, @intCast(f.data.len));
    try put(gpa, out, u16, @intCast(f.name.len));
    try put(gpa, out, u16, 0);
}
