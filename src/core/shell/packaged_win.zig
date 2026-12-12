//! Windows 11 packaged context-menu verbs, the COM part (VeloFiles'
//! packaged_verbs.rs): installed packages from the AppModel repository
//! (60 s cache), IExplorerCommand by CoCreateInstance or the PackagedCom
//! DLL's DllGetClassObject, titles, states, icons and subcommands, and
//! Invoke. Runs on the shell thread.
const std = @import("std");
const builtin = @import("builtin");
const types = @import("types.zig");
const tasks = @import("tasks.zig");
const pkg = @import("packaged.zig");
const fs = @import("../fs/fs.zig");
const com = @import("../../platform/win32/com.zig");
const api = @import("../../platform/win32/shell_api.zig");
const ids = @import("../../platform/win32/shell_guids.zig");
const reg = @import("../../platform/win32/reg.zig");
const sta = @import("../../platform/win32/sta.zig");
const gdi = @import("../../platform/win32/gdi_image.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const is_windows = builtin.os.tag == .windows;

const packages_key = "Software\\Classes\\Local Settings\\Software\\Microsoft\\Windows\\CurrentVersion\\AppModel\\Repository\\Packages";
const blocked_key = "Software\\Microsoft\\Windows\\CurrentVersion\\Shell Extensions\\Blocked";
const cache_ttl_ms: i64 = 60_000;
const LOAD_WITH_ALTERED_SEARCH_PATH: u32 = 0x8;
const ASFW_ANY: u32 = 0xFFFFFFFF;

/// One shown packaged command (children: a submenu).
pub const Shown = struct {
    /// Index into `Query.cmds` (what invoke takes).
    idx: usize,
    clsid: []const u8,
    label: []const u8,
    icon: ?types.Image,
    enabled: bool,
    children: []Shown,
};

/// Shown commands and the IExplorerCommand objects behind them (each
/// holds a reference; `release` them).
pub const Query = struct {
    shown: []Shown = &.{},
    cmds: std.ArrayList(com.Object) = .empty,

    pub fn release(q: *Query, gpa: Allocator) void {
        for (q.cmds.items) |c| com.release(c);
        q.cmds.deinit(gpa);
    }
};

var cache_mutex: Io.Mutex = .init;
var cache_arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
var cache_verbs: []pkg.DeclaredVerb = &.{};
var cache_at_ms: i64 = 0;

fn nowMs(io: Io) i64 {
    return @intCast(@divTrunc(Io.Timestamp.now(io, .awake).nanoseconds, std.time.ns_per_ms));
}

fn windowsAppsDir(a: Allocator, package_full: []const u8) ![]const u8 {
    const pf = fs.getEnv(a, "ProgramFiles") orelse "C:\\Program Files";
    return std.fs.path.join(a, &.{ pf, "WindowsApps", package_full });
}

fn isFile(io: Io, p: []const u8) bool {
    const st = Io.Dir.cwd().statFile(io, p, .{}) catch return false;
    return st.kind == .file;
}

/// The manifest of a package (sparse packages keep it under WindowsApps).
fn manifestPath(a: Allocator, io: Io, root: []const u8, full: []const u8) ?[]const u8 {
    const direct = std.fs.path.join(a, &.{ root, "AppxManifest.xml" }) catch return null;
    if (isFile(io, direct)) return direct;
    const staged = std.fs.path.join(a, &.{ windowsAppsDir(a, full) catch return null, "AppxManifest.xml" }) catch return null;
    return if (isFile(io, staged)) staged else null;
}

/// Declared verbs of the newest installed packages (cached 60 s).
pub fn declaredVerbs(io: Io) []const pkg.DeclaredVerb {
    if (!is_windows) return &.{};
    tasks.lock(&cache_mutex);
    defer tasks.unlock(&cache_mutex);
    const now = nowMs(io);
    if (cache_at_ms != 0 and now - cache_at_ms < cache_ttl_ms) return cache_verbs;
    _ = cache_arena.reset(.retain_capacity);
    const a = cache_arena.allocator();
    cache_verbs = loadDeclared(a, io) catch &.{};
    cache_at_ms = now;
    return cache_verbs;
}

fn loadDeclared(a: Allocator, io: Io) ![]pkg.DeclaredVerb {
    const k = reg.open(reg.HKEY_CURRENT_USER, packages_key, reg.KEY_READ) orelse return &.{};
    const subkeys = k.subkeys(a) catch &.{};
    k.close();
    var out: std.ArrayList(pkg.DeclaredVerb) = .empty;
    for (try pkg.newestOfEach(a, subkeys)) |full| {
        const key_path = try a.print("{s}\\{s}", .{ packages_key, full });
        const root = reg.readString(a, reg.HKEY_CURRENT_USER, key_path, "PackageRootFolder") orelse continue;
        if (root.len == 0) continue;
        const manifest = manifestPath(a, io, root, full) orelse continue;
        const xml = Io.Dir.cwd().readFileAlloc(io, manifest, a, .limited(4 << 20)) catch continue;
        if (std.mem.indexOf(u8, xml, "windows.fileExplorerContextMenus") == null) continue;
        for (try pkg.parseManifest(a, xml)) |d| {
            for (out.items) |o| {
                if (std.mem.eql(u8, o.clsid, d.clsid)) break;
            } else {
                var nd = d;
                nd.package_full = full;
                nd.package_root = root;
                try out.append(a, nd);
            }
        }
    }
    return out.items;
}

fn blockedClsids(a: Allocator) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for ([_]reg.HKEY{ reg.HKEY_CURRENT_USER, reg.HKEY_LOCAL_MACHINE }) |hive| {
        const k = reg.open(hive, blocked_key, reg.KEY_READ) orelse continue;
        defer k.close();
        for (k.valueNames(a) catch &.{}) |name| {
            if (try pkg.normalizeClsid(a, name)) |n| try out.append(a, n);
        }
    }
    return out.items;
}

/// In-proc PackagedCom activation for an unpackaged caller that
/// CoCreateInstance refuses (E_ACCESSDENIED / REGDB_E_CLASSNOTREG).
fn viaPackagedComDll(a: Allocator, io: Io, clsid: *const com.GUID, d: pkg.DeclaredVerb) ?com.Object {
    const rel = a.print("PackagedCom\\Package\\{s}\\Class\\{{{s}}}", .{ d.package_full, d.clsid }) catch return null;
    const dll_rel = reg.readString(a, reg.HKEY_CLASSES_ROOT, rel, "DllPath") orelse
        reg.readString(a, reg.HKEY_CURRENT_USER, a.print("Software\\Classes\\{s}", .{rel}) catch return null, "DllPath") orelse
        reg.readString(a, reg.HKEY_LOCAL_MACHINE, a.print("SOFTWARE\\Classes\\{s}", .{rel}) catch return null, "DllPath") orelse return null;
    const trimmed = std.mem.trim(u8, std.mem.trim(u8, dll_rel, " \t"), "\"");
    if (trimmed.len == 0) return null;
    const dll = if (std.fs.path.isAbsoluteWindows(trimmed)) trimmed else blk: {
        const c = std.fs.path.join(a, &.{ d.package_root, trimmed }) catch return null;
        if (isFile(io, c)) break :blk c;
        const alt = std.fs.path.join(a, &.{ windowsAppsDir(a, d.package_full) catch return null, trimmed }) catch return null;
        if (isFile(io, alt)) break :blk alt;
        return null;
    };
    if (!isFile(io, dll)) return null;
    const w = api.widePath(a, dll) catch return null;
    const hmod = api.LoadLibraryExW(w.ptr, null, LOAD_WITH_ALTERED_SEARCH_PATH) orelse return null;
    var pinned: ?api.HMODULE = null;
    _ = api.GetModuleHandleExW(0x1 | 0x4, @ptrCast(hmod), &pinned); // PIN | FROM_ADDRESS
    const proc = api.GetProcAddress(hmod, @intFromPtr("DllGetClassObject")) orelse return null;
    const GetClassObject = *const fn (*const com.GUID, *const com.GUID, *?com.Object) callconv(.winapi) com.HRESULT;
    const get: GetClassObject = @ptrCast(proc);
    var factory: ?com.Object = null;
    if (com.failed(get(clsid, &ids.IID_IClassFactory, &factory)) or factory == null) return null;
    defer com.release(factory);
    var cmd: ?com.Object = null;
    if (com.failed(com.call(factory.?, ids.slot.cf_create_instance, .{ @as(?*anyopaque, null), &ids.IID_IExplorerCommand, &cmd }))) return null;
    return cmd;
}

fn createCommand(a: Allocator, io: Io, d: pkg.DeclaredVerb) ?com.Object {
    const clsid = pkg.parseGuid(d.clsid) orelse return null;
    var cmd: ?com.Object = null;
    if (!com.failed(api.CoCreateInstance(&clsid, null, api.CLSCTX_INPROC_SERVER | api.CLSCTX_LOCAL_SERVER, &ids.IID_IExplorerCommand, &cmd)) and cmd != null) return cmd;
    return viaPackagedComDll(a, io, &clsid, d);
}

/// An IShellItemArray of `items`, or null.
pub fn makeItemArray(a: Allocator, items: []const []const u8) ?com.Object {
    if (!is_windows) return null;
    var list: std.ArrayList(api.PIDL) = .empty;
    defer for (list.items) |p| api.ILFree(p);
    for (items) |p| {
        const w = api.widePath(a, p) catch continue;
        const id = api.ILCreateFromPathW(w.ptr) orelse continue;
        list.append(a, id) catch {
            api.ILFree(id);
            return null;
        };
    }
    if (list.items.len == 0) return null;
    var arr: ?com.Object = null;
    if (com.failed(api.SHCreateShellItemArrayFromIDLists(@intCast(list.items.len), list.items.ptr, &arr))) return null;
    return arr;
}

fn loadIndirect(a: Allocator, spec: []const u8) ?[]const u8 {
    const w = api.widePath(a, spec) catch return null;
    var buf: [1024]u16 = @splat(0);
    if (com.failed(api.SHLoadIndirectString(w.ptr, &buf, buf.len, null))) return null;
    const end = std.mem.indexOfScalar(u16, &buf, 0) orelse buf.len;
    if (end == 0) return null;
    return api.fromWide(a, buf[0..end]) catch null;
}

/// The best MRT variant (`name.scale-100.png`, ...) of a missing asset.
fn resolveMrt(a: Allocator, io: Io, path: []const u8) ?[]const u8 {
    const dir = std.fs.path.dirnameWindows(path) orelse return null;
    const base = std.fs.path.basenameWindows(path);
    const ext = std.fs.path.extension(base);
    if (ext.len < 2) return null;
    const prefix = std.ascii.allocLowerString(a, base[0 .. base.len - ext.len + 1]) catch return null; // "stem."
    const suffix = std.ascii.allocLowerString(a, ext) catch return null;
    var d = Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch return null;
    defer d.close(io);
    var best: ?[]const u8 = null;
    var best_rank: u32 = std.math.maxInt(u32);
    var it = d.iterate();
    while (it.next(io) catch null) |e| {
        const lower = std.ascii.allocLowerString(a, e.name) catch continue;
        if (!std.mem.startsWith(u8, lower, prefix) or !std.mem.endsWith(u8, lower, suffix)) continue;
        const r = pkg.mrtRank(e.name);
        if (r < best_rank) {
            best_rank = r;
            best = std.fs.path.join(a, &.{ dir, e.name }) catch continue;
        }
    }
    return best;
}

/// An IExplorerCommand icon spec (`@{pkg?ms-resource:...}`, a package
/// asset, `file.dll,-12`) as RGBA, in `a`.
fn resolveIcon(a: Allocator, io: Io, raw: []const u8, full: []const u8, root: []const u8) ?types.Image {
    const t = std.mem.trim(u8, raw, " \t\r\n");
    if (t.len == 0) return null;
    const resolved = if (std.mem.startsWith(u8, t, "@{"))
        loadIndirect(a, t) orelse return null
    else if (t.len >= 12 and std.ascii.eqlIgnoreCase(t[0..12], "ms-resource:")) blk: {
        if (full.len == 0) return null;
        break :blk loadIndirect(a, a.print("@{{{s}?{s}}}", .{ full, t }) catch return null) orelse return null;
    } else t;
    const spec = pkg.splitIconSpec(resolved);
    const norm = a.dupe(u8, spec.path) catch return null;
    std.mem.replaceScalar(u8, norm, '/', '\\');
    if (norm.len == 0) return null;
    var p: []const u8 = norm;
    if (!std.fs.path.isAbsoluteWindows(norm)) {
        const rel = std.mem.trimStart(u8, norm, "\\");
        if (root.len > 0) {
            const cand = std.fs.path.join(a, &.{ root, rel }) catch return null;
            p = cand;
            if (!fs.exists(io, cand) and full.len > 0) {
                const staged = std.fs.path.join(a, &.{ windowsAppsDir(a, full) catch return null, rel }) catch return null;
                if (fs.exists(io, staged)) p = staged;
            }
        }
        if (!fs.exists(io, p) and std.mem.indexOfScalar(u8, rel, '\\') == null and spec.index != null) {
            const sys = fs.getEnv(a, "SystemRoot") orelse "C:\\Windows";
            const dll = std.fs.path.join(a, &.{ sys, "System32", rel }) catch return null;
            if (fs.exists(io, dll)) p = dll;
        }
    }
    if (!fs.exists(io, p) and spec.index == null) p = resolveMrt(a, io, p) orelse return null;
    if (!fs.exists(io, p)) return null;
    var ext_buf: [8]u8 = undefined;
    const ext_raw = std.fs.path.extension(p);
    const ext = if (ext_raw.len > 1 and ext_raw.len <= ext_buf.len + 1) std.ascii.lowerString(&ext_buf, ext_raw[1..]) else "";
    if (std.mem.eql(u8, ext, "png") and (spec.index == null or spec.index.? == 0)) {
        const bytes = Io.Dir.cwd().readFileAlloc(io, p, a, .limited(256 * 1024)) catch return null;
        if (!std.mem.startsWith(u8, bytes, "\x89PNG")) return null;
        const img = gdi.decodePicture(a, bytes) orelse return null;
        return .{ .width = img.width, .height = img.height, .rgba = img.rgba };
    }
    for ([_][]const u8{ "exe", "dll", "ico", "mun" }) |e| {
        if (!std.mem.eql(u8, ext, e)) continue;
        const w = api.widePath(a, p) catch return null;
        var small: ?api.HICON = null;
        var large: ?api.HICON = null;
        if (api.ExtractIconExW(w.ptr, spec.index orelse 0, &large, &small, 1) == 0) return null;
        defer if (small) |h| {
            _ = api.DestroyIcon(h);
        };
        defer if (large) |h| {
            _ = api.DestroyIcon(h);
        };
        const chosen = small orelse large orelse return null;
        const img = gdi.iconToRgba(a, chosen) orelse return null;
        return .{ .width = img.width, .height = img.height, .rgba = img.rgba };
    }
    return null;
}

const Ctx = struct { a: Allocator, gpa: Allocator, io: Io, array: com.Object, full: []const u8, root: []const u8, keep: *std.ArrayList(com.Object) };

fn collect(c: Ctx, cmd: com.Object, clsid: []const u8, depth: u8) ?Shown {
    var state: u32 = 0;
    if (com.failed(com.call(cmd, ids.slot.ec_get_state, .{ c.array, @as(api.BOOL, 1), &state }))) state = 0;
    if (state & api.ECS_HIDDEN != 0) return null;
    var flags: u32 = 0;
    if (com.failed(com.call(cmd, ids.slot.ec_get_flags, .{&flags}))) flags = 0;
    if (flags & (api.ECF_ISSEPARATOR | api.ECF_HIDELABEL) != 0) return null;
    var title_w: ?[*:0]u16 = null;
    if (com.failed(com.call(cmd, ids.slot.ec_get_title, .{ c.array, &title_w }))) return null;
    const raw_title = api.takeCoString(c.a, title_w) orelse return null;
    const no_amp = std.mem.replaceOwned(u8, c.a, raw_title, "&", "") catch return null;
    const label = std.mem.trim(u8, no_amp, " \t\r\n");
    if (label.len == 0) return null;
    var icon: ?types.Image = null;
    var icon_w: ?[*:0]u16 = null;
    if (!com.failed(com.call(cmd, ids.slot.ec_get_icon, .{ c.array, &icon_w }))) {
        if (api.takeCoString(c.a, icon_w)) |spec| icon = resolveIcon(c.a, c.io, spec, c.full, c.root);
    }
    var children: std.ArrayList(Shown) = .empty;
    if (flags & api.ECF_HASSUBCOMMANDS != 0 and depth < 2) {
        var en: ?com.Object = null;
        if (!com.failed(com.call(cmd, ids.slot.ec_enum_sub_commands, .{&en})) and en != null) {
            defer com.release(en);
            while (true) {
                var sub: ?com.Object = null;
                var n: u32 = 0;
                if (com.failed(com.call(en.?, ids.slot.enum_next, .{ @as(u32, 1), &sub, &n })) or n == 0) break;
                const s = sub orelse break;
                const sub_key = c.a.print("{s}:sub{d}", .{ clsid, c.keep.items.len }) catch {
                    com.release(s);
                    break;
                };
                if (collect(c, s, sub_key, depth + 1)) |shown| children.append(c.a, shown) catch {};
                com.release(s); // `collect` kept its own reference when shown
            }
        }
        if (children.items.len == 0) return null;
    }
    const idx = c.keep.items.len;
    c.keep.append(c.gpa, cmd) catch return null;
    com.addRef(cmd);
    return .{ .idx = idx, .clsid = clsid, .label = label, .icon = icon, .enabled = state & api.ECS_DISABLED == 0, .children = children.items };
}

/// The packaged commands for a selection (shell thread). Strings and
/// icons in `a`; `cmds` list in `gpa`.
pub fn queryForItems(a: Allocator, gpa: Allocator, io: Io, items: []const []const u8, background: bool) Query {
    var q: Query = .{};
    if (!is_windows) return q;
    const declared = declaredVerbs(io);
    if (declared.len == 0) return q;
    const blocked = blockedClsids(a) catch &.{};
    const kinds = a.alloc(pkg.ItemKind, items.len) catch return q;
    for (items, kinds) |p, *k| k.* = pkg.kindOf(p, fs.isDir(io, p));
    var shown: std.ArrayList(Shown) = .empty;
    var array: ?com.Object = null;
    defer com.release(array);
    for (declared) |d| {
        if (!pkg.applies(d.types.items, items, kinds, background)) continue;
        for (blocked) |b| {
            if (std.ascii.eqlIgnoreCase(b, d.clsid)) break;
        } else {
            if (array == null) array = makeItemArray(a, items) orelse return q;
            const cmd = createCommand(a, io, d) orelse continue;
            defer com.release(cmd);
            sta.pinComModule(cmd);
            const c: Ctx = .{ .a = a, .gpa = gpa, .io = io, .array = array.?, .full = d.package_full, .root = d.package_root, .keep = &q.cmds };
            if (collect(c, cmd, d.clsid, 0)) |s| shown.append(a, s) catch {};
        }
    }
    q.shown = shown.items;
    return q;
}

/// Invokes a kept command on `items`; an error message or null.
pub fn invokeCommand(a: Allocator, cmd: com.Object, items: []const []const u8) ?[]const u8 {
    if (!is_windows) return "Packaged shell commands need Windows.";
    const array = makeItemArray(a, items) orelse return "Could not build ShellItemArray.";
    defer com.release(array);
    _ = api.AllowSetForegroundWindow(ASFW_ANY);
    const hr = com.call(cmd, ids.slot.ec_invoke, .{ array, @as(?*anyopaque, null) });
    if (com.failed(hr)) return a.print("Packaged shell command failed: 0x{X:0>8}", .{@as(u32, @bitCast(hr))}) catch "Packaged shell command failed.";
    return null;
}

test "nothing packaged off Windows" {
    if (is_windows) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var q = queryForItems(arena.allocator(), std.testing.allocator, std.testing.io, &.{"C:\\x.txt"}, false);
    defer q.release(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), q.shown.len);
    try std.testing.expectEqual(@as(usize, 0), declaredVerbs(std.testing.io).len);
}
