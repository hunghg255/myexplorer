//! Session-only archive passwords (VeloFiles `archivePasswords.ts`), keyed
//! by lowercase path with `\` separators. Never persisted. Passwords are
//! zeroed when dropped.
const std = @import("std");
const types = @import("../core/fs/types.zig");
const Allocator = std.mem.Allocator;

pub const ErrorKind = enum { required, invalid };

/// Which password error a native error message carries, if any.
pub fn classify(message: []const u8) ?ErrorKind {
    if (std.mem.indexOf(u8, message, types.archive_invalid_password) != null) return .invalid;
    if (std.mem.indexOf(u8, message, types.archive_password_required) != null) return .required;
    return null;
}

fn keyOf(gpa: Allocator, path: []const u8) ![]u8 {
    const trimmed = std.mem.trim(u8, path, " \t\r\n");
    const out = try gpa.alloc(u8, trimmed.len);
    for (trimmed, out) |c, *o| o.* = if (c == '/') '\\' else std.ascii.toLower(c);
    return out;
}

pub const ArchivePasswords = struct {
    gpa: Allocator,
    map: std.StringHashMapUnmanaged([]u8) = .empty,
    version: u32 = 0,

    pub fn init(gpa: Allocator) ArchivePasswords {
        return .{ .gpa = gpa };
    }

    pub fn deinit(s: *ArchivePasswords) void {
        s.clearAll();
        s.map.deinit(s.gpa);
    }

    fn drop(s: *ArchivePasswords, key: []const u8, pw: []u8) void {
        std.crypto.secureZero(u8, pw);
        s.gpa.free(pw);
        s.gpa.free(key);
    }

    pub fn get(s: *const ArchivePasswords, path: []const u8) ?[]const u8 {
        var buf: [1024]u8 = undefined;
        var fba: std.heap.FixedBufferAllocator = .init(&buf);
        const key = keyOf(fba.allocator(), path) catch return null;
        return s.map.get(key);
    }

    pub fn set(s: *ArchivePasswords, path: []const u8, password: []const u8) !void {
        const key = try keyOf(s.gpa, path);
        if (key.len == 0 or password.len == 0) return s.gpa.free(key);
        errdefer s.gpa.free(key);
        const pw = try s.gpa.dupe(u8, password);
        errdefer s.gpa.free(pw);
        const gop = try s.map.getOrPut(s.gpa, key);
        if (gop.found_existing) {
            s.gpa.free(key);
            std.crypto.secureZero(u8, gop.value_ptr.*);
            s.gpa.free(gop.value_ptr.*);
        }
        gop.value_ptr.* = pw;
        s.version +%= 1;
    }

    pub fn clear(s: *ArchivePasswords, path: []const u8) void {
        var buf: [1024]u8 = undefined;
        var fba: std.heap.FixedBufferAllocator = .init(&buf);
        const key = keyOf(fba.allocator(), path) catch return;
        const kv = s.map.fetchRemove(key) orelse return;
        s.drop(kv.key, kv.value);
        s.version +%= 1;
    }

    pub fn clearAll(s: *ArchivePasswords) void {
        if (s.map.count() == 0) return;
        var it = s.map.iterator();
        while (it.next()) |e| s.drop(e.key_ptr.*, e.value_ptr.*);
        s.map.clearRetainingCapacity();
        s.version +%= 1;
    }
};

const t = std.testing;

test "archive passwords" {
    var s = ArchivePasswords.init(t.allocator);
    defer s.deinit();
    try s.set("C:/Data/Secret.zip", "pw1");
    try t.expectEqualStrings("pw1", s.get("c:\\data\\secret.ZIP").?);
    try s.set("C:\\data\\secret.zip", "pw2");
    try t.expectEqualStrings("pw2", s.get("C:/Data/Secret.zip").?);
    try s.set("C:\\x.zip", "");
    try t.expect(s.get("C:\\x.zip") == null);
    s.clear("C:\\DATA\\secret.zip");
    try t.expect(s.get("C:\\data\\secret.zip") == null);
    try s.set("C:\\a.7z", "q");
    s.clearAll();
    try t.expectEqual(@as(u32, 0), s.map.count());
    try t.expectEqual(ErrorKind.invalid, classify("open failed: ARCHIVE_INVALID_PASSWORD: bad").?);
    try t.expectEqual(ErrorKind.required, classify("ARCHIVE_PASSWORD_REQUIRED:x").?);
    try t.expect(classify("disk full") == null);
}
