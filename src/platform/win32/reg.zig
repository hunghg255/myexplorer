//! The registry for core/shell (advapi32, winreg.h): open keys, read
//! strings and DWORDs, enumerate subkeys and value names, write strings,
//! delete empty keys. Elsewhere every lookup finds nothing.
const std = @import("std");
const builtin = @import("builtin");

pub const HKEY = *opaque {};
pub const HKEY_CLASSES_ROOT: HKEY = @ptrFromInt(0x80000000);
pub const HKEY_CURRENT_USER: HKEY = @ptrFromInt(0x80000001);
pub const HKEY_LOCAL_MACHINE: HKEY = @ptrFromInt(0x80000002);

pub const KEY_QUERY_VALUE: u32 = 0x0001;
pub const KEY_SET_VALUE: u32 = 0x0002;
pub const KEY_ENUMERATE_SUB_KEYS: u32 = 0x0008;
pub const KEY_READ: u32 = 0x20019;
pub const REG_SZ: u32 = 1;
pub const REG_EXPAND_SZ: u32 = 2;
pub const REG_DWORD: u32 = 4;
const ERROR_SUCCESS: i32 = 0;

/// advapi32 on Windows; elsewhere stubs that find nothing, so callers
/// compile (and run) everywhere.
const sys = if (builtin.os.tag == .windows) struct {
    pub extern "advapi32" fn RegOpenKeyExW(key: HKEY, sub: [*:0]const u16, opts: u32, sam: u32, out: *?HKEY) callconv(.winapi) i32;
    pub extern "advapi32" fn RegCreateKeyExW(key: HKEY, sub: [*:0]const u16, reserved: u32, class: ?[*:0]const u16, opts: u32, sam: u32, sa: ?*anyopaque, out: *?HKEY, disposition: ?*u32) callconv(.winapi) i32;
    pub extern "advapi32" fn RegCloseKey(key: HKEY) callconv(.winapi) i32;
    pub extern "advapi32" fn RegQueryValueExW(key: HKEY, name: ?[*:0]const u16, reserved: ?*u32, kind: ?*u32, data: ?[*]u8, len: ?*u32) callconv(.winapi) i32;
    pub extern "advapi32" fn RegSetValueExW(key: HKEY, name: ?[*:0]const u16, reserved: u32, kind: u32, data: ?[*]const u8, len: u32) callconv(.winapi) i32;
    pub extern "advapi32" fn RegEnumKeyExW(key: HKEY, index: u32, name: [*]u16, len: *u32, reserved: ?*u32, class: ?[*]u16, class_len: ?*u32, time: ?*anyopaque) callconv(.winapi) i32;
    pub extern "advapi32" fn RegEnumValueW(key: HKEY, index: u32, name: [*]u16, len: *u32, reserved: ?*u32, kind: ?*u32, data: ?[*]u8, data_len: ?*u32) callconv(.winapi) i32;
    pub extern "advapi32" fn RegDeleteKeyW(key: HKEY, sub: [*:0]const u16) callconv(.winapi) i32;
    pub extern "advapi32" fn RegDeleteValueW(key: HKEY, name: [*:0]const u16) callconv(.winapi) i32;
} else struct {
    pub fn RegOpenKeyExW(key: HKEY, sub: [*:0]const u16, opts: u32, sam: u32, out: *?HKEY) i32 {
        _ = key;
        _ = sub;
        _ = opts;
        _ = sam;
        _ = out;
        return 2;
    }
    pub fn RegCreateKeyExW(key: HKEY, sub: [*:0]const u16, reserved: u32, class: ?[*:0]const u16, opts: u32, sam: u32, sa: ?*anyopaque, out: *?HKEY, disposition: ?*u32) i32 {
        _ = key;
        _ = sub;
        _ = reserved;
        _ = class;
        _ = opts;
        _ = sam;
        _ = sa;
        _ = out;
        _ = disposition;
        return 2;
    }
    pub fn RegCloseKey(key: HKEY) i32 {
        _ = key;
        return 2;
    }
    pub fn RegQueryValueExW(key: HKEY, name: ?[*:0]const u16, reserved: ?*u32, kind: ?*u32, data: ?[*]u8, len: ?*u32) i32 {
        _ = key;
        _ = name;
        _ = reserved;
        _ = kind;
        _ = data;
        _ = len;
        return 2;
    }
    pub fn RegSetValueExW(key: HKEY, name: ?[*:0]const u16, reserved: u32, kind: u32, data: ?[*]const u8, len: u32) i32 {
        _ = key;
        _ = name;
        _ = reserved;
        _ = kind;
        _ = data;
        _ = len;
        return 2;
    }
    pub fn RegEnumKeyExW(key: HKEY, index: u32, name: [*]u16, len: *u32, reserved: ?*u32, class: ?[*]u16, class_len: ?*u32, time: ?*anyopaque) i32 {
        _ = key;
        _ = index;
        _ = name;
        _ = len;
        _ = reserved;
        _ = class;
        _ = class_len;
        _ = time;
        return 2;
    }
    pub fn RegEnumValueW(key: HKEY, index: u32, name: [*]u16, len: *u32, reserved: ?*u32, kind: ?*u32, data: ?[*]u8, data_len: ?*u32) i32 {
        _ = key;
        _ = index;
        _ = name;
        _ = len;
        _ = reserved;
        _ = kind;
        _ = data;
        _ = data_len;
        return 2;
    }
    pub fn RegDeleteKeyW(key: HKEY, sub: [*:0]const u16) i32 {
        _ = key;
        _ = sub;
        return 2;
    }
    pub fn RegDeleteValueW(key: HKEY, name: [*:0]const u16) i32 {
        _ = key;
        _ = name;
        return 2;
    }
};

/// An open key; `close` it.
pub const Key = struct {
    h: HKEY,

    pub fn close(k: Key) void {
        _ = sys.RegCloseKey(k.h);
    }

    /// The REG_SZ / REG_EXPAND_SZ value `name` (null: the default value),
    /// unexpanded, as UTF-8 in `gpa`; null when missing or another type.
    pub fn string(k: Key, gpa: std.mem.Allocator, name: ?[]const u8) ?[]u8 {
        var kind: u32 = 0;
        return k.stringKind(gpa, name, &kind);
    }

    pub fn stringKind(k: Key, gpa: std.mem.Allocator, name: ?[]const u8, kind: *u32) ?[]u8 {
        var nbuf: [512]u16 = undefined;
        const n = if (name) |s| wideZ(&nbuf, s) orelse return null else null;
        var len: u32 = 0;
        if (sys.RegQueryValueExW(k.h, n, null, kind, null, &len) != ERROR_SUCCESS) return null;
        if (len < 2 or (kind.* != REG_SZ and kind.* != REG_EXPAND_SZ)) return null;
        const buf = gpa.alloc(u16, (len + 1) / 2) catch return null;
        defer gpa.free(buf);
        if (sys.RegQueryValueExW(k.h, n, null, kind, @ptrCast(buf.ptr), &len) != ERROR_SUCCESS) return null;
        var units = buf[0..@min(buf.len, len / 2)];
        while (units.len > 0 and units[units.len - 1] == 0) units = units[0 .. units.len - 1];
        if (std.mem.indexOfScalar(u16, units, 0)) |z| units = units[0..z];
        return std.unicode.wtf16LeToWtf8Alloc(gpa, units) catch null;
    }

    /// The REG_DWORD value `name`, or null.
    pub fn dword(k: Key, name: []const u8) ?u32 {
        var nbuf: [512]u16 = undefined;
        const n = wideZ(&nbuf, name) orelse return null;
        var kind: u32 = 0;
        var v: u32 = 0;
        var len: u32 = 4;
        if (sys.RegQueryValueExW(k.h, n, null, &kind, @ptrCast(&v), &len) != ERROR_SUCCESS) return null;
        if (kind != REG_DWORD) return null;
        return v;
    }

    /// Names of the subkeys, in `arena`.
    pub fn subkeys(k: Key, arena: std.mem.Allocator) ![][]u8 {
        var out: std.ArrayList([]u8) = .empty;
        var i: u32 = 0;
        var buf: [512]u16 = undefined;
        while (true) : (i += 1) {
            var len: u32 = buf.len;
            if (sys.RegEnumKeyExW(k.h, i, &buf, &len, null, null, null, null) != ERROR_SUCCESS) break;
            try out.append(arena, try std.unicode.wtf16LeToWtf8Alloc(arena, buf[0..len]));
        }
        return out.items;
    }

    /// Names of the values, in `arena`.
    pub fn valueNames(k: Key, arena: std.mem.Allocator) ![][]u8 {
        var out: std.ArrayList([]u8) = .empty;
        var i: u32 = 0;
        var buf: [512]u16 = undefined;
        while (true) : (i += 1) {
            var len: u32 = buf.len;
            if (sys.RegEnumValueW(k.h, i, &buf, &len, null, null, null, null) != ERROR_SUCCESS) break;
            try out.append(arena, try std.unicode.wtf16LeToWtf8Alloc(arena, buf[0..len]));
        }
        return out.items;
    }

    /// Sets the REG_SZ value `name` (null: the default value).
    pub fn setString(k: Key, gpa: std.mem.Allocator, name: ?[]const u8, value: []const u8) !void {
        var nbuf: [512]u16 = undefined;
        const n = if (name) |s| wideZ(&nbuf, s) orelse return error.NameTooLong else null;
        const v = try std.unicode.wtf8ToWtf16LeAllocZ(gpa, value);
        defer gpa.free(v);
        const bytes: [*]const u8 = @ptrCast(v.ptr);
        const rc = sys.RegSetValueExW(k.h, n, 0, REG_SZ, bytes, @intCast((v.len + 1) * 2));
        if (rc != ERROR_SUCCESS) return error.RegistryWrite;
    }

    pub fn deleteValue(k: Key, name: []const u8) void {
        var nbuf: [512]u16 = undefined;
        const n = wideZ(&nbuf, name) orelse return;
        _ = sys.RegDeleteValueW(k.h, n);
    }
};

/// Opens `sub` of `root` for `sam` access, or null.
pub fn open(root: HKEY, sub: []const u8, sam: u32) ?Key {
    var buf: [1024]u16 = undefined;
    const s = wideZ(&buf, sub) orelse return null;
    var out: ?HKEY = null;
    if (sys.RegOpenKeyExW(root, s, 0, sam, &out) != ERROR_SUCCESS) return null;
    return .{ .h = out orelse return null };
}

/// Opens or creates `sub` of `root` for writing.
pub fn create(root: HKEY, sub: []const u8) !Key {
    var buf: [1024]u16 = undefined;
    const s = wideZ(&buf, sub) orelse return error.NameTooLong;
    var out: ?HKEY = null;
    if (sys.RegCreateKeyExW(root, s, 0, null, 0, KEY_READ | KEY_SET_VALUE, null, &out, null) != ERROR_SUCCESS) return error.RegistryWrite;
    return .{ .h = out orelse return error.RegistryWrite };
}

/// Deletes `sub` of `root` when it has no subkeys (RegDeleteKeyW refuses others).
pub fn deleteKey(root: HKEY, sub: []const u8) void {
    var buf: [1024]u16 = undefined;
    const s = wideZ(&buf, sub) orelse return;
    _ = sys.RegDeleteKeyW(root, s);
}

/// One string value of `root\sub`, or null.
pub fn readString(gpa: std.mem.Allocator, root: HKEY, sub: []const u8, name: ?[]const u8) ?[]u8 {
    const k = open(root, sub, KEY_QUERY_VALUE) orelse return null;
    defer k.close();
    return k.string(gpa, name);
}

/// One DWORD value of `root\sub`, or null.
pub fn readDword(root: HKEY, sub: []const u8, name: []const u8) ?u32 {
    const k = open(root, sub, KEY_QUERY_VALUE) orelse return null;
    defer k.close();
    return k.dword(name);
}

fn wideZ(buf: []u16, s: []const u8) ?[*:0]const u16 {
    // A UTF-8 byte makes at most one UTF-16 unit.
    if (s.len >= buf.len) return null;
    const n = std.unicode.wtf8ToWtf16Le(buf[0 .. buf.len - 1], s) catch return null;
    buf[n] = 0;
    return @ptrCast(buf.ptr);
}

test "wideZ terminates" {
    var buf: [8]u16 = undefined;
    const p = wideZ(&buf, "Ab").?;
    try std.testing.expectEqual(@as(u16, 'A'), p[0]);
    try std.testing.expectEqual(@as(u16, 0), p[2]);
}
