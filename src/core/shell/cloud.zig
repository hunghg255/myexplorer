//! Cloud sync folders (VeloFiles' cloud_wsl.rs): OneDrive accounts, the
//! Explorer navigation pane's cloud namespace roots, the sync roots
//! registered with the Cloud Files API (SyncRootManager), Dropbox's
//! info.json and well-known folders in the profile. Paths that are not
//! folders are skipped; duplicates by path, case-insensitive.
const std = @import("std");
const builtin = @import("builtin");
const types = @import("types.zig");
const fs = @import("../fs/fs.zig");
const reg = @import("../../platform/win32/reg.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const is_windows = builtin.os.tag == .windows;

/// Lower-case, `/` made `\`, trailing separators dropped ("c:\" kept).
pub fn normalizePathKey(a: Allocator, path: []const u8) ![]const u8 {
    const t = std.mem.trim(u8, path, " \t\r\n");
    var buf = try a.alloc(u8, t.len + 1);
    var n: usize = 0;
    for (t) |c| {
        buf[n] = std.ascii.toLower(if (c == '/') '\\' else c);
        n += 1;
    }
    while (n > 0 and buf[n - 1] == '\\') n -= 1;
    if (n == 2 and buf[1] == ':') {
        buf[2] = '\\';
        n = 3;
    }
    return buf[0..n];
}

/// `%VAR%` expanded, trimmed, trailing separators dropped ("D:\" kept).
pub fn cleanCloudPath(a: Allocator, raw: []const u8) ![]const u8 {
    const expanded = try expandEnvVars(a, std.mem.trim(u8, raw, " \t\r\n"));
    var t = std.mem.trim(u8, expanded, " \t\r\n");
    while (t.len > 0 and (t[t.len - 1] == '\\' or t[t.len - 1] == '/')) t = t[0 .. t.len - 1];
    if (t.len == 2 and t[1] == ':') return a.print("{s}\\", .{t});
    return t;
}

/// `%NAME%` replaced by the variable; unknown ones kept as written.
pub fn expandEnvVars(a: Allocator, input: []const u8) ![]const u8 {
    return expandWith(a, input, envLookup);
}

fn envLookup(a: Allocator, name: []const u8) ?[]const u8 {
    return fs.getEnv(a, name);
}

pub fn expandWith(a: Allocator, input: []const u8, lookup: *const fn (Allocator, []const u8) ?[]const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var rest = input;
    while (std.mem.indexOfScalar(u8, rest, '%')) |start| {
        try out.appendSlice(a, rest[0..start]);
        const after = rest[start + 1 ..];
        const end = std.mem.indexOfScalar(u8, after, '%') orelse {
            try out.appendSlice(a, rest[start..]);
            return out.items;
        };
        const name = after[0..end];
        if (name.len > 0) if (lookup(a, name)) |v| {
            try out.appendSlice(a, v);
            rest = after[end + 1 ..];
            continue;
        };
        try out.append(a, '%');
        try out.appendSlice(a, name);
        try out.append(a, '%');
        rest = after[end + 1 ..];
    }
    try out.appendSlice(a, rest);
    return out.items;
}

fn hasWordToken(hay: []const u8, token: []const u8) bool {
    var i: usize = 0;
    while (i < hay.len) {
        while (i < hay.len and !std.ascii.isAlphanumeric(hay[i])) i += 1;
        const start = i;
        while (i < hay.len and std.ascii.isAlphanumeric(hay[i])) i += 1;
        if (i > start and std.mem.eql(u8, hay[start..i], token)) return true;
    }
    return false;
}

/// The provider key for a folder by its label and path (Rust's order).
pub fn classifyProvider(label: []const u8, path: []const u8) []const u8 {
    var buf: [1024]u8 = undefined;
    const joined = std.fmt.bufPrint(&buf, "{s} {s}", .{ label, path }) catch return "cloud";
    const hay = std.ascii.lowerString(joined, joined);
    const has = struct {
        fn f(h: []const u8, n: []const u8) bool {
            return std.mem.indexOf(u8, h, n) != null;
        }
    }.f;
    if (has(hay, "onedrive")) return "onedrive";
    if (has(hay, "icloud")) return "icloud";
    if (has(hay, "dropbox")) return "dropbox";
    if (has(hay, "google drive") or has(hay, "googledrive") or has(hay, "drivefs") or std.mem.endsWith(u8, hay, "my drive") or has(hay, "\\my drive")) return "google-drive";
    if (has(hay, "proton")) return "proton";
    if (has(hay, "megasync") or hasWordToken(hay, "mega")) return "mega";
    if (has(hay, "nextcloud")) return "nextcloud";
    if (has(hay, "owncloud")) return "owncloud";
    if (has(hay, "nutstore") or has(hay, "坚果云")) return "nutstore";
    if (has(hay, "synology")) return "synology";
    if (has(hay, "pcloud")) return "pcloud";
    if (has(hay, "baidu") or has(hay, "百度网盘")) return "baidu";
    if (has(hay, "aliyun") or has(hay, "alidrive") or has(hay, "阿里云盘")) return "aliyun";
    if (has(hay, "box sync") or has(hay, "box drive") or hasWordToken(hay, "box")) return "box";
    return "cloud";
}

/// (label, path) pairs of Dropbox's info.json (personal, business).
pub fn parseDropboxInfo(a: Allocator, raw: []const u8) ![]const [2][]const u8 {
    var out: std.ArrayList([2][]const u8) = .empty;
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{}) catch return out.items;
    if (v != .object) return out.items;
    const keys = [_][2][]const u8{ .{ "personal", "Dropbox" }, .{ "business", "Dropbox Business" } };
    for (keys) |k| {
        const acct = v.object.get(k[0]) orelse continue;
        if (acct != .object) continue;
        const p = acct.object.get("path") orelse continue;
        if (p != .string) continue;
        const t = std.mem.trim(u8, p.string, " \t\r\n");
        if (t.len > 0) try out.append(a, .{ k[1], t });
    }
    return out.items;
}

fn providerRank(p: []const u8) u8 {
    const order = [_][]const u8{ "onedrive", "icloud", "dropbox", "google-drive", "proton", "mega", "nutstore", "nextcloud", "synology" };
    for (order, 0..) |o, i| if (std.mem.eql(u8, o, p)) return @intCast(i);
    return 9;
}

fn lessThan(_: void, a: types.CloudDriveItem, b: types.CloudDriveItem) bool {
    const ra = providerRank(a.provider);
    const rb = providerRank(b.provider);
    if (ra != rb) return ra < rb;
    return std.ascii.lessThanIgnoreCase(a.label, b.label);
}

pub fn sortCloudDrives(items: []types.CloudDriveItem) void {
    std.mem.sort(types.CloudDriveItem, items, {}, lessThan);
}

/// Collects folders, deduplicated by normalized path.
pub const Collector = struct {
    a: Allocator,
    io: Io,
    out: std.ArrayList(types.CloudDriveItem) = .empty,
    seen: std.StringHashMapUnmanaged(void) = .empty,
    /// Tests skip the folder check.
    check_dirs: bool = true,

    pub fn push(c: *Collector, provider: ?[]const u8, label: []const u8, raw_path: []const u8) !void {
        const clean = try cleanCloudPath(c.a, raw_path);
        if (clean.len == 0) return;
        if (c.check_dirs and !fs.isDir(c.io, clean)) return;
        const key = try normalizePathKey(c.a, clean);
        const gop = try c.seen.getOrPut(c.a, key);
        if (gop.found_existing) return;
        const trimmed = std.mem.trim(u8, label, " \t");
        const final_label = if (trimmed.len > 0) trimmed else blk: {
            const b = std.fs.path.basenameWindows(clean);
            break :blk if (b.len > 0) b else clean;
        };
        try c.out.append(c.a, .{ .provider = provider orelse classifyProvider(final_label, clean), .label = final_label, .path = clean });
    }
};

const profile_folders = [_][3][]const u8{
    .{ "iCloudDrive", "icloud", "iCloud Drive" },       .{ "iCloud Drive", "icloud", "iCloud Drive" },
    .{ "Dropbox", "dropbox", "Dropbox" },               .{ "Google Drive", "google-drive", "Google Drive" },
    .{ "My Drive", "google-drive", "Google Drive" },    .{ "Proton Drive", "proton", "Proton Drive" },
    .{ "MEGA", "mega", "MEGA" },                        .{ "MEGAsync", "mega", "MEGA" },
    .{ "Box", "box", "Box" },                           .{ "Nextcloud", "nextcloud", "Nextcloud" },
    .{ "ownCloud", "owncloud", "ownCloud" },            .{ "Nutstore", "nutstore", "Nutstore" },
    .{ "坚果云", "nutstore", "坚果云" },
    .{ "我的坚果云", "nutstore", "我的坚果云" },
    .{ "SynologyDrive", "synology", "Synology Drive" }, .{ "Synology Drive", "synology", "Synology Drive" },
    .{ "pCloudDrive", "pcloud", "pCloud" },             .{ "pCloud", "pcloud", "pCloud" },
    .{ "BaiduNetdisk", "baidu", "Baidu Netdisk" },
    .{ "百度网盘", "baidu", "百度网盘" },
    .{ "AliyunDrive", "aliyun", "Aliyun Drive" },
    .{ "阿里云盘", "aliyun", "阿里云盘" },
};

const unix_folders = [_][3][]const u8{
    .{ "Dropbox", "dropbox", "Dropbox" },                .{ "OneDrive", "onedrive", "OneDrive" },
    .{ "Google Drive", "google-drive", "Google Drive" }, .{ "Nextcloud", "nextcloud", "Nextcloud" },
};

/// The cloud folders, strings in `arena`.
pub fn list(arena: Allocator, io: Io) ![]types.CloudDriveItem {
    var c: Collector = .{ .a = arena, .io = io };
    if (is_windows) {
        try collectOneDrive(&c);
        try collectNamespace(&c);
        try collectSyncRoots(&c);
        try collectDropbox(&c);
    }
    const home = fs.getEnv(arena, if (is_windows) "USERPROFILE" else "HOME");
    if (home) |h| for (if (is_windows) &profile_folders else &unix_folders) |f| {
        try c.push(f[1], f[2], try fs.joinPath(arena, h, f[0]));
    };
    sortCloudDrives(c.out.items);
    return c.out.items;
}

fn collectOneDrive(c: *Collector) !void {
    const root_path = "Software\\Microsoft\\OneDrive\\Accounts";
    if (reg.open(reg.HKEY_CURRENT_USER, root_path, reg.KEY_QUERY_VALUE | reg.KEY_ENUMERATE_SUB_KEYS)) |root| {
        defer root.close();
        for (try root.subkeys(c.a)) |acct| {
            const key = reg.open(reg.HKEY_CURRENT_USER, try c.a.print("{s}\\{s}", .{ root_path, acct }), reg.KEY_QUERY_VALUE) orelse continue;
            defer key.close();
            const folder = try regExpanded(c.a, key, "UserFolder") orelse continue;
            const display = std.mem.trim(u8, try regExpanded(c.a, key, "DisplayName") orelse "", " \t");
            const label = if (display.len == 0)
                (if (std.ascii.eqlIgnoreCase(acct, "personal")) "OneDrive" else try c.a.print("OneDrive - {s}", .{acct}))
            else if (std.ascii.findIgnoreCase(display, "onedrive") != null) display else try c.a.print("OneDrive - {s}", .{display});
            try c.push("onedrive", label, folder);
        }
    }
    const envs = [_][2][]const u8{ .{ "OneDriveConsumer", "OneDrive" }, .{ "OneDriveCommercial", "OneDrive - Work" }, .{ "OneDrive", "OneDrive" } };
    for (envs) |e| if (fs.getEnv(c.a, e[0])) |p| try c.push("onedrive", e[1], p);
}

fn collectNamespace(c: *Collector) !void {
    const ns = "Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\Desktop\\NameSpace";
    const root = reg.open(reg.HKEY_CURRENT_USER, ns, reg.KEY_QUERY_VALUE | reg.KEY_ENUMERATE_SUB_KEYS) orelse return;
    defer root.close();
    for (try root.subkeys(c.a)) |clsid| {
        if (clsid.len == 0 or clsid[0] != '{') continue;
        const clsid_path = try c.a.print("Software\\Classes\\CLSID\\{s}", .{clsid});
        const ck = reg.open(reg.HKEY_CURRENT_USER, clsid_path, reg.KEY_QUERY_VALUE) orelse continue;
        defer ck.close();
        if (ck.dword("System.IsPinnedToNameSpaceTree")) |v| if (v == 0) continue;
        const bag = reg.open(reg.HKEY_CURRENT_USER, try c.a.print("{s}\\Instance\\InitPropertyBag", .{clsid_path}), reg.KEY_QUERY_VALUE) orelse continue;
        defer bag.close();
        const target = try regExpanded(c.a, bag, "TargetFolderPath") orelse continue;
        var label = std.mem.trim(u8, try regExpanded(c.a, ck, null) orelse "", " \t");
        if (label.len == 0) {
            if (reg.readString(c.a, reg.HKEY_CURRENT_USER, try c.a.print("{s}\\{s}", .{ ns, clsid }), null)) |s| label = std.mem.trim(u8, s, " \t");
        }
        try c.push(null, label, target);
    }
}

/// Sync roots the Cloud Files API knows (HKLM SyncRootManager), the
/// current user's `UserSyncRoots` values; the label is the folder name.
fn collectSyncRoots(c: *Collector) !void {
    const base = "SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\Explorer\\SyncRootManager";
    const root = reg.open(reg.HKEY_LOCAL_MACHINE, base, reg.KEY_READ) orelse return;
    defer root.close();
    for (try root.subkeys(c.a)) |id| {
        const k = reg.open(reg.HKEY_LOCAL_MACHINE, try c.a.print("{s}\\{s}\\UserSyncRoots", .{ base, id }), reg.KEY_READ) orelse continue;
        defer k.close();
        for (try k.valueNames(c.a)) |sid| {
            const p = k.string(c.a, sid) orelse continue;
            try c.push(null, "", p);
        }
    }
}

fn collectDropbox(c: *Collector) !void {
    for ([_][]const u8{ "APPDATA", "LOCALAPPDATA" }) |env| {
        const base = fs.getEnv(c.a, env) orelse continue;
        const p = try std.mem.concat(c.a, u8, &.{ base, "\\Dropbox\\info.json" });
        const raw = Io.Dir.cwd().readFileAlloc(c.io, p, c.a, .limited(1 << 20)) catch continue;
        for (try parseDropboxInfo(c.a, raw)) |pair| try c.push("dropbox", pair[0], pair[1]);
    }
}

/// A string value, expanded when REG_EXPAND_SZ.
pub fn regExpanded(a: Allocator, k: reg.Key, name: ?[]const u8) !?[]const u8 {
    var kind: u32 = 0;
    const s = k.stringKind(a, name, &kind) orelse return null;
    if (kind == reg.REG_EXPAND_SZ) return try expandEnvVars(a, s);
    return s;
}

test "path keys and cleaning" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("c:\\", try normalizePathKey(a, "C:"));
    try std.testing.expectEqualStrings("d:\\work\\x", try normalizePathKey(a, " D:/Work/X\\ "));
    try std.testing.expectEqualStrings("D:\\", try cleanCloudPath(a, "D:\\\\"));
    try std.testing.expectEqualStrings("E:\\Box", try cleanCloudPath(a, " E:\\Box\\ "));
}

test "env expansion keeps unknown variables" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const L = struct {
        fn f(_: Allocator, n: []const u8) ?[]const u8 {
            return if (std.mem.eql(u8, n, "HOME")) "/home/me" else null;
        }
    };
    try std.testing.expectEqualStrings("/home/me/x %NOPE% 50%", try expandWith(arena.allocator(), "%HOME%/x %NOPE% 50%", L.f));
}

test "providers classify as Rust" {
    try std.testing.expectEqualStrings("onedrive", classifyProvider("OneDrive - Contoso", "C:\\x"));
    try std.testing.expectEqualStrings("google-drive", classifyProvider("", "G:\\My Drive"));
    try std.testing.expectEqualStrings("mega", classifyProvider("MEGA", "C:\\Users\\me\\MEGA"));
    try std.testing.expectEqualStrings("cloud", classifyProvider("Megabytes", "C:\\Megabytes"));
    try std.testing.expectEqualStrings("box", classifyProvider("Box", "C:\\Users\\me\\Box"));
    try std.testing.expectEqualStrings("nutstore", classifyProvider("坚果云", "C:\\x"));
    try std.testing.expectEqualStrings("cloud", classifyProvider("Sandbox", "C:\\Sandbox"));
}

test "dropbox info and sorting" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pairs = try parseDropboxInfo(a, "{\"personal\":{\"path\":\" C:\\\\Dropbox \"},\"business\":{\"path\":\"D:\\\\Biz\"}}");
    try std.testing.expectEqual(@as(usize, 2), pairs.len);
    try std.testing.expectEqualStrings("C:\\Dropbox", pairs[0][1]);
    try std.testing.expectEqualStrings("Dropbox Business", pairs[1][0]);
    try std.testing.expectEqual(@as(usize, 0), (try parseDropboxInfo(a, "nope")).len);

    var c: Collector = .{ .a = a, .io = std.testing.io, .check_dirs = false };
    try c.push(null, "Zed", "C:\\Users\\me\\pCloud");
    try c.push("dropbox", "Dropbox", "C:\\Dropbox\\");
    try c.push("dropbox", "Dropbox again", "c:/dropbox");
    try c.push("onedrive", "OneDrive", "C:\\OneDrive");
    sortCloudDrives(c.out.items);
    try std.testing.expectEqual(@as(usize, 3), c.out.items.len);
    try std.testing.expectEqualStrings("onedrive", c.out.items[0].provider);
    try std.testing.expectEqualStrings("pcloud", c.out.items[2].provider);
}
