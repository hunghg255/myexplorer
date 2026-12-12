//! Shell context menus on the shell thread (VeloFiles' context_menu.rs):
//! IContextMenu (IContextMenu2/3 for submenus and owner-drawn items) for
//! files, multi-selections and folder backgrounds, merged with packaged
//! IExplorerCommand verbs. `query` returns rows to draw ourselves and
//! keeps a live session (at most 4) to invoke; `showNative` shows the
//! real popup (TrackPopupMenuEx, dark when Windows is). Off Windows:
//! empty menus and "dismissed".
const std = @import("std");
const builtin = @import("builtin");
const types = @import("types.zig");
const model = @import("menu_model.zig");
const packaged_win = @import("packaged_win.zig");
const com = @import("../../platform/win32/com.zig");
const api = @import("../../platform/win32/shell_api.zig");
const ids = @import("../../platform/win32/shell_guids.zig");
const sta = @import("../../platform/win32/sta.zig");
const w32 = @import("../../platform/win32/win32.zig");
const gdi = @import("../../platform/win32/gdi_image.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const HWND = w32.HWND;
const is_windows = builtin.os.tag == .windows;
const page = std.heap.page_allocator;
const Item = types.ShellMenuItem;
const R = types.Result;

pub const max_sessions = 4;
pub const query_timeout_ms = 8_000;
pub const invoke_timeout_ms = 10_000;
pub const native_timeout_ms = 600_000;

/// A kept menu: lives on the shell thread until invoked or released.
const Session = struct {
    id: u64,
    arena: std.heap.ArenaAllocator,
    cm: ?com.Object = null,
    hmenu: ?api.HMENU = null,
    dir: ?[]const u8 = null,
    items: []const []const u8 = &.{},
    pkg: packaged_win.Query = .{},

    fn destroy(s: *Session) void {
        if (s.hmenu) |h| _ = api.DestroyMenu(h);
        com.release(s.cm);
        s.pkg.release(page);
        s.arena.deinit();
        page.destroy(s);
    }
};

// Touched on the shell thread only.
var sessions: std.ArrayList(*Session) = .empty;
var next_session = std.atomic.Value(u64).init(1);

fn keepSession(s: *Session) void {
    sessions.append(page, s) catch return s.destroy();
    while (sessions.items.len > max_sessions) sessions.orderedRemove(0).destroy();
}

fn takeSession(id: u64) ?*Session {
    for (sessions.items, 0..) |s, i| if (s.id == id) return sessions.orderedRemove(i);
    return null;
}

fn hex(hr: com.HRESULT) u32 {
    return @bitCast(hr);
}

fn parsePidl(a: Allocator, path: []const u8) !api.PIDL {
    const w = try api.widePath(a, path);
    var pidl: ?api.PIDL = null;
    if (com.failed(api.SHParseDisplayName(w.ptr, null, &pidl, 0, null)) or pidl == null) return error.ParseFailed;
    return pidl.?;
}

fn bindFolder(a: Allocator, path: []const u8) !com.Object {
    const pidl = try parsePidl(a, path);
    defer api.CoTaskMemFree(pidl);
    var sf: ?com.Object = null;
    if (com.failed(api.SHBindToObject(null, pidl, null, &ids.IID_IShellFolder, &sf)) or sf == null) return error.BindFailed;
    return sf.?;
}

fn uiObject(sf: com.Object, owner: ?HWND, children: []const api.PIDL, iid: *const com.GUID) ?com.Object {
    var out: ?com.Object = null;
    if (com.failed(com.call(sf, ids.slot.sf_get_ui_object_of, .{ owner, @as(u32, @intCast(children.len)), children.ptr, iid, @as(?*u32, null), &out }))) return null;
    return out;
}

fn menuForOne(a: Allocator, owner: ?HWND, item: []const u8) !com.Object {
    const abs = try parsePidl(a, item);
    defer api.CoTaskMemFree(abs);
    var sf: ?com.Object = null;
    var last: ?api.PIDL = null;
    if (com.failed(api.SHBindToParent(abs, &ids.IID_IShellFolder, &sf, &last)) or sf == null) return error.BindFailed;
    defer com.release(sf);
    return uiObject(sf.?, owner, &.{last.?}, &ids.IID_IContextMenu) orelse error.NoMenu;
}

fn freePidls(list: []const api.PIDL) void {
    for (list) |p| api.CoTaskMemFree(p);
}

fn menuAcrossFolders(a: Allocator, owner: ?HWND, items: []const []const u8) !com.Object {
    var abs: std.ArrayList(api.PIDL) = .empty;
    defer freePidls(abs.items);
    for (items) |p| try abs.append(a, try parsePidl(a, p));
    var sf: ?com.Object = null;
    var last: ?api.PIDL = null;
    if (com.failed(api.SHBindToParent(abs.items[0], &ids.IID_IShellFolder, &sf, &last)) or sf == null) return error.BindFailed;
    defer com.release(sf);
    const assoc = uiObject(sf.?, owner, &.{last.?}, &ids.IID_IQueryAssociations) orelse return error.NoAssociations;
    defer com.release(assoc);
    var desktop: ?com.Object = null;
    if (com.failed(api.SHGetDesktopFolder(&desktop)) or desktop == null) return error.NoDesktop;
    defer com.release(desktop);
    const dcm: api.DEFCONTEXTMENU = .{ .hwnd = owner, .psf = desktop, .cidl = @intCast(abs.items.len), .apidl = abs.items.ptr, .punkAssociationInfo = assoc };
    var cm: ?com.Object = null;
    if (com.failed(api.SHCreateDefaultContextMenu(&dcm, &ids.IID_IContextMenu, &cm)) or cm == null) return error.NoMenu;
    return cm.?;
}

fn menuForItems(a: Allocator, owner: ?HWND, items: []const []const u8) !com.Object {
    if (items.len == 0) return error.NoItems;
    if (items.len == 1) return menuForOne(a, owner, items[0]);
    same: {
        const parent = std.fs.path.dirnameWindows(items[0]) orelse break :same;
        for (items) |p| if (!std.mem.eql(u8, std.fs.path.dirnameWindows(p) orelse "", parent)) break :same;
        const sf = bindFolder(a, parent) catch break :same;
        defer com.release(sf);
        var abs: std.ArrayList(api.PIDL) = .empty;
        defer freePidls(abs.items);
        var children: std.ArrayList(api.PIDL) = .empty;
        for (items) |p| {
            const pidl = parsePidl(a, p) catch break :same;
            try abs.append(a, pidl);
            try children.append(a, api.ILFindLastID(pidl));
        }
        if (uiObject(sf, owner, children.items, &ids.IID_IContextMenu)) |cm| return cm;
    }
    return menuAcrossFolders(a, owner, items);
}

fn menuForBackground(a: Allocator, owner: ?HWND, dir: []const u8) !com.Object {
    const sf = try bindFolder(a, dir);
    defer com.release(sf);
    var cm: ?com.Object = null;
    if (com.failed(com.call(sf, ids.slot.sf_create_view_object, .{ owner, &ids.IID_IContextMenu, &cm })) or cm == null) return error.NoMenu;
    return cm.?;
}

fn menuFor(a: Allocator, owner: ?HWND, paths: []const []const u8, background: bool) !com.Object {
    return if (background) menuForBackground(a, owner, paths[0]) else menuForItems(a, owner, paths);
}

fn verbOf(a: Allocator, cm: com.Object, offset: u32) []const u8 {
    var buf: [256]u16 = @splat(0);
    if (com.failed(com.call(cm, ids.slot.cm_get_command_string, .{ @as(usize, offset), api.GCS_VERBW, @as(?*u32, null), @as([*]u8, @ptrCast(&buf)), @as(u32, buf.len) }))) return "";
    const end = std.mem.indexOfScalar(u16, &buf, 0) orelse buf.len;
    return api.fromWide(a, buf[0..end]) catch "";
}

const Handlers = struct { cm2: ?com.Object, cm3: ?com.Object };

fn handleMenuMsg(h: *const Handlers, msg: u32, wp: w32.WPARAM, lp: w32.LPARAM) ?w32.LRESULT {
    if (h.cm3) |c3| {
        var res: w32.LRESULT = 0;
        if (!com.failed(com.call(c3, ids.slot.cm3_handle_menu_msg2, .{ msg, wp, lp, &res }))) return res;
    } else if (h.cm2) |c2| {
        if (!com.failed(com.call(c2, ids.slot.cm2_handle_menu_msg, .{ msg, wp, lp }))) return 0;
    }
    return null;
}

fn itemIcon(a: Allocator, mii: *const api.MENUITEMINFOW) ?types.Image {
    const mark = if (mii.fState & api.MFS_CHECKED != 0) mii.hbmpChecked else mii.hbmpUnchecked;
    const img = gdi.menuBitmapToRgba(a, mii.hbmpItem) orelse gdi.menuBitmapToRgba(a, mark) orelse return null;
    return .{ .width = img.width, .height = img.height, .rgba = img.rgba };
}

/// The rows of an HMENU (submenus initialised and read, depth <= 2).
fn readHmenu(a: Allocator, cm: com.Object, h: *const Handlers, hmenu: api.HMENU, depth: u32) ![]Item {
    var out: std.ArrayList(Item) = .empty;
    const n = api.GetMenuItemCount(hmenu);
    var i: u32 = 0;
    while (i < @max(n, 0)) : (i += 1) {
        var buf: [512]u16 = @splat(0);
        var mii: api.MENUITEMINFOW = .{
            .fMask = api.MIIM_FTYPE | api.MIIM_STATE | api.MIIM_ID | api.MIIM_SUBMENU | api.MIIM_STRING | api.MIIM_BITMAP | api.MIIM_CHECKMARKS,
            .dwTypeData = &buf,
            .cch = buf.len - 1,
        };
        if (api.GetMenuItemInfoW(hmenu, i, 1, &mii) == 0) continue;
        if (mii.fType & api.MFT_SEPARATOR != 0) {
            try out.append(a, model.separator(.classic));
            continue;
        }
        const raw = try api.fromWide(a, buf[0..@min(mii.cch, buf.len)]);
        const lbl = try model.parseWin32Label(a, raw);
        if (lbl.label.len == 0) continue;
        const in_range = mii.wID >= 1 and mii.wID <= 0x7FFF;
        const verb = if (in_range) verbOf(a, cm, mii.wID - 1) else "";
        if (depth == 0 and model.isHiddenVerb(verb)) continue;
        var children: []Item = &.{};
        if (mii.hSubMenu) |sub| {
            if (depth >= 2) continue;
            _ = handleMenuMsg(h, api.WM_INITMENUPOPUP, @intFromPtr(sub), @intCast(i));
            children = try model.normalizeSeparators(a, try readHmenu(a, cm, h, sub, depth + 1));
            if (children.len == 0) continue;
        }
        const id: u32 = if (mii.hSubMenu == null and in_range) mii.wID else 0;
        if (id == 0 and children.len == 0) continue;
        try out.append(a, .{
            .key = try model.makeStableKey(a, "verb", verb, lbl.label),
            .id = id,
            .label = lbl.label,
            .shortcut = lbl.shortcut,
            .verb = verb,
            .icon = itemIcon(a, &mii),
            .enabled = mii.fState & api.MFS_DISABLED == 0,
            .source = .classic,
            .children = children,
        });
    }
    return out.items;
}

fn menuFlags(background: bool, extended: bool) u32 {
    var flags = api.CMF_NORMAL | api.CMF_EXPLORE;
    if (!background) flags |= api.CMF_CANRENAME;
    if (extended) flags |= api.CMF_EXTENDEDVERBS;
    return flags;
}

fn lowerKey(a: Allocator, label: []const u8) ![]const u8 {
    return std.ascii.allocLowerString(a, label);
}

const QueryArgs = struct { []const []const u8, bool, bool, Io };

fn queryOnThread(_: Allocator, owner: ?HWND, args: QueryArgs) R(types.ShellMenuResult) {
    const s = page.create(Session) catch return .{ .err = "Out of memory." };
    s.* = .{ .id = next_session.fetchAdd(1, .monotonic), .arena = .init(page) };
    const a = s.arena.allocator();
    const r = buildSession(a, owner, s, args) catch {
        s.destroy();
        return .{ .err = "Out of memory." };
    };
    keepSession(s);
    return .{ .ok = r };
}

fn buildSession(a: Allocator, owner: ?HWND, s: *Session, args: QueryArgs) !types.ShellMenuResult {
    const paths = args[0];
    const background = args[1];
    s.items = try a.dupe([]const u8, paths);
    s.dir = model.workingDir(paths, background);
    var merged: std.ArrayList(Item) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    // 1. Windows 11 packaged verbs (NanaZip, Notepad++, PowerToys, ...).
    s.pkg = packaged_win.queryForItems(a, page, args[3], paths, background);
    for (s.pkg.shown) |p| {
        const item = try model.convertPackaged(a, p);
        try seen.put(a, try lowerKey(a, item.label), {});
        try merged.append(a, item);
    }
    if (merged.items.len > 0) try merged.append(a, model.separator(.packaged));
    // 2. Classic shell extensions (7-Zip, TortoiseGit, ...).
    if (menuFor(a, owner, paths, background)) |cm| {
        sta.pinComModule(cm);
        if (api.CreatePopupMenu()) |hmenu| {
            if (!com.failed(com.call(cm, ids.slot.cm_query_context_menu, .{ hmenu, @as(u32, 0), @as(u32, 1), @as(u32, 0x7FFF), menuFlags(background, args[2]) }))) {
                const h: Handlers = .{ .cm2 = com.query(cm, &ids.IID_IContextMenu2), .cm3 = com.query(cm, &ids.IID_IContextMenu3) };
                defer com.release(h.cm2);
                defer com.release(h.cm3);
                for (try readHmenu(a, cm, &h, hmenu, 0)) |item| {
                    if (!item.separator) {
                        const gop = try seen.getOrPut(a, try lowerKey(a, item.label));
                        if (gop.found_existing) continue;
                    }
                    try merged.append(a, item);
                }
                s.cm = cm;
                s.hmenu = hmenu;
            } else {
                _ = api.DestroyMenu(hmenu);
                com.release(cm);
            }
        } else com.release(cm);
    } else |_| {}
    return .{ .session_id = s.id, .items = try model.normalizeSeparators(a, merged.items) };
}

fn copyPaths(a: Allocator, paths: []const []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (paths) |p| {
        if (std.mem.trim(u8, p, " \t\r\n").len == 0) continue;
        const c = try a.dupe(u8, p);
        std.mem.replaceScalar(u8, c, '/', '\\');
        try out.append(a, c);
    }
    return out.items;
}

/// The menu for items (or a folder background) as rows, with a session
/// to invoke; rows in `a`. No paths: session 0 and no rows.
pub fn query(a: Allocator, io: Io, paths: []const []const u8, background: bool, extended: bool) !R(types.ShellMenuResult) {
    if (!is_windows) return .{ .ok = .{ .session_id = 0, .items = &.{} } };
    const C = sta.Call(R(types.ShellMenuResult), QueryArgs);
    const c = try C.create(queryOnThread);
    defer c.release();
    const list = try copyPaths(c.arena(), paths);
    if (list.len == 0) return .{ .ok = .{ .session_id = 0, .items = &.{} } };
    if (!c.start(.{ list, background, extended, io })) return .{ .err = "Timed out querying Windows shell context menu." };
    const r = c.wait(query_timeout_ms) orelse return .{ .err = "Timed out querying Windows shell context menu." };
    return switch (r.*) {
        .ok => |m| .{ .ok = .{ .session_id = m.session_id, .items = try model.dupeItems(a, m.items) } },
        .err => |e| .{ .err = try a.dupe(u8, e) },
    };
}

fn invokeClassic(a: Allocator, owner: ?HWND, cm: com.Object, dir: ?[]const u8, offset: u32, pt: w32.POINT) R([]const u8) {
    const verb = verbOf(a, cm, offset);
    if (std.ascii.eqlIgnoreCase(verb, "rename")) return .{ .ok = "rename" };
    var dir_a: ?[:0]const u8 = null;
    var dir_w: ?[:0]u16 = null;
    if (dir) |d| {
        for (d) |ch| {
            if (ch >= 0x80) break;
        } else dir_a = a.dupeSentinel(u8, d, 0) catch null;
        dir_w = api.widePath(a, d) catch null;
    }
    var info: api.CMINVOKECOMMANDINFOEX = .{
        .fMask = api.CMIC_MASK_UNICODE | api.CMIC_MASK_PTINVOKE,
        .hwnd = owner,
        .lpVerb = offset,
        .lpVerbW = offset,
        .lpDirectory = if (dir_a) |d| d.ptr else null,
        .lpDirectoryW = if (dir_w) |d| d.ptr else null,
        .ptInvoke = pt,
    };
    const hr = com.call(cm, ids.slot.cm_invoke_command, .{&info});
    if (com.failed(hr)) return .{ .err = a.print("Shell command failed: 0x{X:0>8}", .{hex(hr)}) catch "Shell command failed." };
    return .{ .ok = a.print("invoked:{s}", .{verb}) catch "invoked:" };
}

const InvokeArgs = struct { u64, u32, i32, i32 };

fn invokeOnThread(a: Allocator, owner: ?HWND, args: InvokeArgs) R([]const u8) {
    const s = takeSession(args[0]) orelse return .{ .err = "Context menu session expired." };
    defer s.destroy();
    const item_id = args[1];
    if (item_id >= model.pkg_cmd_base) {
        const idx = item_id - model.pkg_cmd_base;
        if (idx >= s.pkg.cmds.items.len) return .{ .err = "Packaged shell command index out of bounds." };
        if (packaged_win.invokeCommand(a, s.pkg.cmds.items[idx], s.items)) |msg| return .{ .err = msg };
        return .{ .ok = "invoked:packaged" };
    }
    if (item_id == 0) return .{ .ok = "dismissed" };
    const cm = s.cm orelse return .{ .err = "Classic context menu session unavailable." };
    var pt: w32.POINT = .{ .x = args[2], .y = args[3] };
    if (pt.x == 0 and pt.y == 0) _ = api.GetCursorPos(&pt);
    return invokeClassic(a, owner, cm, s.dir, item_id - 1, pt);
}

/// Runs a row of a session (which ends): "rename" for the rename verb
/// (the app renames inline), "invoked:<verb>", "invoked:packaged",
/// "dismissed" for id 0. `x`/`y` 0,0: at the cursor.
pub fn invoke(a: Allocator, session_id: u64, item_id: u32, x: i32, y: i32) !R([]const u8) {
    if (!is_windows) return .{ .ok = "dismissed" };
    const C = sta.Call(R([]const u8), InvokeArgs);
    const c = try C.create(invokeOnThread);
    defer c.release();
    if (!c.start(.{ session_id, item_id, x, y })) return .{ .err = "Timed out invoking shell command." };
    const r = c.wait(invoke_timeout_ms) orelse return .{ .err = "Timed out invoking shell command." };
    return switch (r.*) {
        .ok => |v| .{ .ok = try a.dupe(u8, v) },
        .err => |e| .{ .err = try a.dupe(u8, e) },
    };
}

const ReleaseTask = struct {
    task: sta.Task = .{ .run = run },
    id: u64,

    fn run(t: *sta.Task, _: ?HWND) void {
        const r: *ReleaseTask = @fieldParentPtr("task", t);
        defer page.destroy(r);
        if (r.id == 0) {
            for (sessions.items) |s| s.destroy();
            sessions.clearRetainingCapacity();
        } else if (takeSession(r.id)) |s| s.destroy();
    }
};

fn postRelease(id: u64) void {
    if (!is_windows) return;
    const t = page.create(ReleaseTask) catch return;
    t.* = .{ .id = id };
    if (!sta.postIfStarted(&t.task)) page.destroy(t);
}

/// Drops a session (no-op for 0).
pub fn release(session_id: u64) void {
    if (session_id != 0) postRelease(session_id);
}

/// Drops every session (safe at quit).
pub fn releaseAll() void {
    postRelease(0);
}

/// Dark popup menus when Windows uses the dark theme (uxtheme ordinals
/// 135 SetPreferredAppMode(AllowDark) and 136 FlushMenuThemes).
fn applyMenuTheme() void {
    const ux = api.LoadLibraryW(std.unicode.utf8ToUtf16LeStringLiteral("uxtheme.dll")) orelse return;
    if (api.GetProcAddress(ux, 135)) |p| {
        const set_mode: *const fn (i32) callconv(.winapi) i32 = @ptrCast(p);
        _ = set_mode(1);
    }
    if (api.GetProcAddress(ux, 136)) |p| {
        const flush: *const fn () callconv(.winapi) void = @ptrCast(p);
        flush();
    }
}

fn hookFunc(ctx: *anyopaque, msg: u32, wp: w32.WPARAM, lp: w32.LPARAM) ?w32.LRESULT {
    const h: *const Handlers = @ptrCast(@alignCast(ctx));
    return switch (msg) {
        api.WM_INITMENUPOPUP, api.WM_DRAWITEM, api.WM_MEASUREITEM, api.WM_MENUCHAR => handleMenuMsg(h, msg, wp, lp),
        else => null,
    };
}

const NativeArgs = struct { []const []const u8, bool, bool, ?w32.POINT };

fn nativeOnThread(a: Allocator, owner_opt: ?HWND, args: NativeArgs) R([]const u8) {
    const owner = owner_opt orelse return .{ .err = "The shell thread has no window." };
    const paths = args[0];
    const background = args[1];
    const cm = menuFor(a, owner, paths, background) catch |err| return .{ .err = a.print("Could not build the context menu: {s}", .{@errorName(err)}) catch "Could not build the context menu." };
    defer com.release(cm);
    sta.pinComModule(cm);
    var pt: w32.POINT = .{};
    if (args[3]) |p| pt = p else _ = api.GetCursorPos(&pt);
    const hmenu = api.CreatePopupMenu() orelse return .{ .err = "CreatePopupMenu failed." };
    defer _ = api.DestroyMenu(hmenu);
    const hr = com.call(cm, ids.slot.cm_query_context_menu, .{ hmenu, @as(u32, 0), @as(u32, 1), @as(u32, 0x7FFF), menuFlags(background, args[2]) });
    if (com.failed(hr)) return .{ .err = a.print("QueryContextMenu failed: 0x{X:0>8}", .{hex(hr)}) catch "QueryContextMenu failed." };
    var h: Handlers = .{ .cm2 = com.query(cm, &ids.IID_IContextMenu2), .cm3 = com.query(cm, &ids.IID_IContextMenu3) };
    defer com.release(h.cm2);
    defer com.release(h.cm3);
    sta.menu_hook = .{ .ctx = &h, .func = hookFunc };
    applyMenuTheme();
    _ = w32.SetForegroundWindow(owner);
    const cmd = api.TrackPopupMenuEx(hmenu, api.TPM_RETURNCMD | api.TPM_RIGHTBUTTON, pt.x, pt.y, owner, null);
    _ = w32.PostMessageW(owner, api.WM_NULL, 0, 0);
    sta.menu_hook = null;
    if (cmd <= 0) return .{ .ok = "dismissed" };
    return invokeClassic(a, owner, cm, model.workingDir(paths, background), @as(u32, @intCast(cmd)) - 1, pt);
}

/// The real shell popup at `at` (screen coordinates; null: the cursor),
/// owned by the shell thread's window; the chosen verb as `invoke` says.
pub fn showNative(a: Allocator, paths: []const []const u8, background: bool, extended: bool, at: ?w32.POINT) !R([]const u8) {
    if (!is_windows) return .{ .ok = "dismissed" };
    const C = sta.Call(R([]const u8), NativeArgs);
    const c = try C.create(nativeOnThread);
    defer c.release();
    const list = try copyPaths(c.arena(), paths);
    if (list.len == 0) return .{ .ok = "dismissed" };
    if (!c.start(.{ list, background, extended, at })) return .{ .err = "Native context menu timed out." };
    const r = c.wait(native_timeout_ms) orelse return .{ .err = "Native context menu timed out." };
    return switch (r.*) {
        .ok => |v| .{ .ok = try a.dupe(u8, v) },
        .err => |e| .{ .err = try a.dupe(u8, e) },
    };
}

test "menus are empty off Windows" {
    if (is_windows) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const q = (try query(a, std.testing.io, &.{"/tmp"}, true, false)).ok;
    try std.testing.expectEqual(@as(u64, 0), q.session_id);
    try std.testing.expectEqualStrings("dismissed", (try invoke(a, 1, 1, 0, 0)).ok);
    try std.testing.expectEqualStrings("dismissed", (try showNative(a, &.{"/tmp"}, false, false, null)).ok);
    release(1);
    releaseAll();
    try std.testing.expectEqual(@as(u32, api.CMF_EXPLORE | api.CMF_CANRENAME | api.CMF_EXTENDEDVERBS), menuFlags(false, true));
}
