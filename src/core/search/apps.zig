//! Launcher apps (Rust `apps.rs`): Start Menu and Desktop shortcuts
//! (`.lnk .url .appref-ms .exe`, depth <= 4, noise demoted, folder and
//! document shortcuts dropped by lnk.zig) plus 16 built-in Windows tools
//! with English and Chinese keywords. Pinyin is precomputed per app.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const pinyin = @import("pinyin.zig");
const lower = @import("lower.zig");
const lnk = @import("lnk.zig");
const sys = @import("sys.zig");

pub const AppRecord = struct {
    name: []const u8,
    keywords_lower: []const u8,
    pinyin_init: ?[]const u8,
    pinyin_all: ?[]const u8,
    path: []const u8,
    subtitle: []const u8,
    extension: []const u8,
    priority: i32,
};

pub const AppList = struct {
    arena: std.heap.ArenaAllocator,
    items: []AppRecord = &.{},

    pub fn deinit(l: *AppList) void {
        l.arena.deinit();
        l.* = undefined;
    }
};

/// Where shortcuts are looked for; each is optional.
pub const Roots = struct {
    program_data: ?[]const u8 = null,
    app_data: ?[]const u8 = null,
    user_profile: ?[]const u8 = null,
    public: ?[]const u8 = null,
};

/// name, target, keywords, subtitle.
pub const builtin_tools = [_][4][]const u8{
    .{ "Windows Terminal", "wt.exe", "wt terminal shell console 终端", "System Tool" },
    .{ "Command Prompt", "cmd.exe", "cmd dos console 命令行", "System Tool" },
    .{ "PowerShell", "powershell.exe", "ps pwsh shell 终端", "System Tool" },
    .{ "Notepad", "notepad.exe", "txt editor 记事本", "System Tool" },
    .{ "Calculator", "calc.exe", "calc math 计算器", "System Tool" },
    .{ "Task Manager", "taskmgr.exe", "taskmgr process cpu 任务管理器", "System Tool" },
    .{ "Control Panel", "control.exe", "control settings 控制面板", "System Tool" },
    .{ "Windows Settings", "ms-settings:", "settings system 系统设置", "System Tool" },
    .{ "Registry Editor", "regedit.exe", "regedit registry 注册表", "System Tool" },
    .{ "Paint", "mspaint.exe", "mspaint draw 画图", "System Tool" },
    .{ "Snipping Tool", "snippingtool.exe", "screenshot snip 截图", "System Tool" },
    .{ "Device Manager", "devmgmt.msc", "devmgmt hardware 设备管理器", "System Tool" },
    .{ "Services", "services.msc", "services daemon 服务", "System Tool" },
    .{ "Resource Monitor", "resmon.exe", "resmon perf 资源监视器", "System Tool" },
    .{ "Disk Management", "diskmgmt.msc", "diskmgmt partition 磁盘管理", "System Tool" },
    .{ "File Explorer (Windows)", "explorer.exe", "explorer 资源管理器", "System Tool" },
};

/// The roots from the environment (`ProgramData`, `APPDATA`, `USERPROFILE`, `PUBLIC`), in `arena`.
pub fn envRoots(arena: Allocator) Roots {
    return .{
        .program_data = sys.getEnv(arena, "ProgramData"),
        .app_data = sys.getEnv(arena, "APPDATA"),
        .user_profile = sys.getEnv(arena, "USERPROFILE"),
        .public = sys.getEnv(arena, "PUBLIC"),
    };
}

const Scanner = struct {
    a: Allocator,
    io: Io,
    seen: std.StringHashMapUnmanaged(void) = .empty,
    out: std.ArrayList(AppRecord) = .empty,

    fn add(s: *Scanner, name: []const u8, path: []const u8, subtitle: []const u8, keywords: []const u8, ext: []const u8, priority: i32) !void {
        const combined = if (keywords.len == 0) name else try std.mem.concat(s.a, u8, &.{ name, " ", keywords });
        try s.out.append(s.a, .{
            .name = name,
            .keywords_lower = try lower.lowerAlloc(s.a, keywords),
            .pinyin_init = try pinyin.initials(s.a, combined),
            .pinyin_all = try pinyin.full(s.a, combined),
            .path = path,
            .subtitle = subtitle,
            .extension = ext,
            .priority = priority,
        });
    }

    fn collect(s: *Scanner, dir_path: []const u8, subtitle: []const u8, priority: i32, depth: u32) !void {
        if (depth > 4) return;
        var dir = Io.Dir.cwd().openDir(s.io, dir_path, .{ .iterate = true }) catch return;
        defer dir.close(s.io);
        var it = dir.iterate();
        while (it.next(s.io) catch null) |e| {
            const path = try std.fs.path.join(s.a, &.{ dir_path, e.name });
            if (e.kind == .directory) {
                try s.collect(path, subtitle, priority, depth + 1);
                continue;
            }
            const ext_raw = lnk.pathExtension(e.name) orelse continue;
            const ext = try lower.lowerAlloc(s.a, ext_raw);
            const known = for ([_][]const u8{ "lnk", "url", "appref-ms", "exe" }) |k| {
                if (std.mem.eql(u8, ext, k)) break true;
            } else false;
            if (!known) continue;
            if (std.mem.eql(u8, ext, "lnk") and !s.isAppLnkFile(dir, e.name)) continue;
            const stem = std.mem.trim(u8, e.name[0 .. e.name.len - ext.len - 1], &std.ascii.whitespace);
            if (stem.len == 0) continue;
            const name = try s.a.dupe(u8, stem);
            const low = try lower.lowerAlloc(s.a, name);
            const dir_name = std.fs.path.basename(dir_path);
            const hint = if (std.ascii.eqlIgnoreCase(dir_name, "Programs") or std.ascii.eqlIgnoreCase(dir_name, "Desktop")) "" else dir_name;
            const adj = if (isNoise(low)) priority - 50 else if (isObscureApplet(hint, depth)) priority - 22 else priority + 15;
            const gop = try s.seen.getOrPut(s.a, low);
            if (gop.found_existing) continue;
            const sub = if (hint.len == 0) subtitle else try std.mem.concat(s.a, u8, &.{ subtitle, " · ", hint });
            try s.add(name, path, sub, hint, ext, adj);
        }
    }

    fn isAppLnkFile(s: *Scanner, dir: Io.Dir, name: []const u8) bool {
        var buf: [64 * 1024]u8 = undefined;
        // Unreadable shortcuts are kept, as in Rust.
        const bytes = dir.readFile(s.io, name, &buf) catch return true;
        var wide: [1024]u8 = undefined;
        return switch (lnk.classify(bytes, &wide)) {
            .app => true,
            .not_app => false,
            .target => |t| lnk.targetIsApp(t, builtin.os.tag == .windows and isDir(s.io, t)),
        };
    }
};

fn isDir(io: Io, path: []const u8) bool {
    const st = Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return st.kind == .directory;
}

fn isNoise(name_lower: []const u8) bool {
    if (std.mem.startsWith(u8, name_lower, "uninstall") or std.mem.startsWith(u8, name_lower, "卸载")) return true;
    for ([_][]const u8{ "uninstall ", "readme", "license", "release notes", "help", "documentation", "website", "manual" }) |n| {
        if (std.mem.indexOf(u8, name_lower, n) != null) return true;
    }
    return false;
}

fn isObscureApplet(parent_hint: []const u8, depth: u32) bool {
    if (depth >= 2) return true;
    var buf: [256]u8 = undefined;
    const n = @min(parent_hint.len, buf.len);
    const p = std.ascii.lowerString(buf[0..n], parent_hint[0..n]);
    for ([_][]const u8{ "accessibility", "administrative tools", "maintenance", "windows ease of access", "system tools", "windows accessories" }) |k| {
        if (std.mem.indexOf(u8, p, k) != null) return true;
    }
    return std.mem.endsWith(u8, p, " tools") or std.mem.eql(u8, p, "vc");
}

/// Scans the shortcut roots and adds the built-in tools.
pub fn scan(gpa: Allocator, io: Io, roots: Roots) Allocator.Error!AppList {
    var list: AppList = .{ .arena = .init(gpa) };
    errdefer list.deinit();
    var s: Scanner = .{ .a = list.arena.allocator(), .io = io };
    const sm = "Microsoft" ++ sep ++ "Windows" ++ sep ++ "Start Menu" ++ sep ++ "Programs";
    const plan = [_]struct { ?[]const u8, []const u8, []const u8, i32 }{
        .{ roots.program_data, sm, "Start Menu", 30 },
        .{ roots.app_data, sm, "Start Menu", 32 },
        .{ roots.user_profile, "Desktop", "Desktop App", 22 },
        .{ roots.public, "Desktop", "Desktop App", 20 },
    };
    for (plan) |p| {
        const base = p[0] orelse continue;
        const root = try std.fs.path.join(s.a, &.{ base, p[1] });
        s.collect(root, p[2], p[3], 0) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
        };
    }
    for (builtin_tools) |t| {
        const key = try lower.lowerAlloc(s.a, t[0]);
        const gop = try s.seen.getOrPut(s.a, key);
        if (gop.found_existing) continue;
        try s.add(t[0], t[1], t[3], t[2], if (std.mem.endsWith(u8, t[1], ".exe")) "exe" else "", 18);
    }
    list.items = s.out.items;
    return list;
}

const sep = std.fs.path.sep_str;

const testing = std.testing;

test "scans builtin apps and shortcut folders" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);
    try tmp.dir.createDirPath(io, "Desktop" ++ sep ++ "Games");
    try tmp.dir.writeFile(io, .{ .sub_path = "Desktop" ++ sep ++ "Orca Slicer.url", .data = "[InternetShortcut]" });
    try tmp.dir.writeFile(io, .{ .sub_path = "Desktop" ++ sep ++ "Uninstall Orca.exe", .data = "MZ" });
    try tmp.dir.writeFile(io, .{ .sub_path = "Desktop" ++ sep ++ "notes.txt", .data = "x" });
    try tmp.dir.writeFile(io, .{ .sub_path = "Desktop" ++ sep ++ "Games" ++ sep ++ "展会模型.exe", .data = "MZ" });

    var list = try scan(testing.allocator, io, .{ .user_profile = root });
    defer list.deinit();
    var found_calc = false;
    var orca: ?AppRecord = null;
    var uninstall: ?AppRecord = null;
    var cjk: ?AppRecord = null;
    for (list.items) |a| {
        if (std.mem.eql(u8, a.name, "Calculator")) found_calc = true;
        if (std.mem.eql(u8, a.name, "Orca Slicer")) orca = a;
        if (std.mem.eql(u8, a.name, "Uninstall Orca")) uninstall = a;
        if (std.mem.eql(u8, a.name, "展会模型")) cjk = a;
        try testing.expect(!std.mem.eql(u8, a.name, "notes"));
    }
    try testing.expect(found_calc);
    try testing.expectEqual(@as(i32, 22 + 15), orca.?.priority);
    try testing.expectEqualStrings("Desktop App", orca.?.subtitle);
    try testing.expectEqualStrings("url", orca.?.extension);
    try testing.expectEqual(@as(i32, 22 - 50), uninstall.?.priority);
    try testing.expectEqualStrings("Desktop App · Games", cjk.?.subtitle);
    try testing.expectEqual(@as(i32, 22 + 15), cjk.?.priority);
    try testing.expectEqualStrings("zhmxgames", cjk.?.pinyin_init.?);
    try testing.expectEqual(builtin_tools.len + 3, list.items.len);
}
