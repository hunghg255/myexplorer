//! A stand-in Explorer window for IShellWindows (VeloFiles'
//! ShellSelectionProxy in open_in_folder.rs): one COM object answering
//! IWebBrowserApp (with IWebBrowser and IDispatch), IServiceProvider,
//! IShellView (with IOleWindow) and IFolderView, so that a caller of
//! SHOpenFolderAndSelectItems hands it the items to select. Most methods
//! say E_NOTIMPL; SelectItem and SelectAndPositionItems record paths.
//!
//! Slots that only fail share one stub taking just `this`: fine on x64 and
//! ARM64, where the caller cleans the stack (callers skip x86).
const std = @import("std");
const builtin = @import("builtin");
const com = @import("com.zig");
const api = @import("shell_api.zig");
const ids = @import("shell_guids.zig");

const HRESULT = com.HRESULT;
const page = std.heap.page_allocator;
const is_windows = builtin.os.tag == .windows;

const DISP_E_MEMBERNOTFOUND: HRESULT = @bitCast(@as(u32, 0x80020003));
const DISP_E_UNKNOWNNAME: HRESULT = @bitCast(@as(u32, 0x80020006));
pub const SVSI_SELECT: u32 = 0x1;
pub const SVSI_EDIT: u32 = 0x3;
pub const SVSI_ENSUREVISIBLE: u32 = 0x8;
pub const SVSI_FOCUSED: u32 = 0x10;
const select_mask = SVSI_SELECT | SVSI_FOCUSED | SVSI_ENSUREVISIBLE | SVSI_EDIT;

/// Turns a child id (relative to the folder) into a path, in `gpa`.
pub const Resolver = *const fn (gpa: std.mem.Allocator, folder: ?api.PIDL, child: api.PIDL) ?[]u8;

/// What the proxy saw; lives on the capture thread (STA calls come there).
pub const Capture = struct {
    gpa: std.mem.Allocator,
    items: std.ArrayList([]u8) = .empty,
    /// Milliseconds (any clock) of the last recorded item; 0 for none.
    last_ms: i64 = 0,
    now_ms: *const fn () i64,

    pub fn deinit(c: *Capture) void {
        for (c.items.items) |s| c.gpa.free(s);
        c.items.deinit(c.gpa);
    }

    fn add(c: *Capture, path: []u8) void {
        for (c.items.items) |s| if (std.ascii.eqlIgnoreCase(s, path)) {
            c.gpa.free(path);
            c.last_ms = c.now_ms();
            return;
        };
        c.items.append(c.gpa, path) catch {
            c.gpa.free(path);
            return;
        };
        c.last_ms = c.now_ms();
    }
};

const Slot = ?*const anyopaque;

pub const Proxy = struct {
    app: *const [52]Slot = &app_vtbl,
    sp: *const [4]Slot = &sp_vtbl,
    sv: *const [16]Slot = &sv_vtbl,
    fv: *const [17]Slot = &fv_vtbl,
    refs: u32 = 1,
    hwnd: ?api.HWND,
    folder: ?api.PIDL,
    capture: *Capture,
    resolve: Resolver,

    pub fn create(hwnd: ?api.HWND, folder: ?api.PIDL, capture: *Capture, resolve: Resolver) !*Proxy {
        const p = try page.create(Proxy);
        p.* = .{ .hwnd = hwnd, .folder = folder, .capture = capture, .resolve = resolve };
        return p;
    }

    /// The object as IUnknown / IDispatch / IWebBrowserApp.
    pub fn dispatch(p: *Proxy) com.Object {
        return @ptrCast(&p.app);
    }

    fn record(p: *Proxy, child: ?api.PIDL, flags: u32) HRESULT {
        const c = child orelse return com.S_OK;
        if (flags != 0 and flags & select_mask == 0) return com.S_OK;
        const path = p.resolve(p.capture.gpa, p.folder, c) orelse return com.S_OK;
        p.capture.add(path);
        return com.S_OK;
    }
};

fn fromApp(this: *anyopaque) *Proxy {
    const f: *(*const [52]Slot) = @ptrCast(@alignCast(this));
    return @fieldParentPtr("app", f);
}
fn fromSp(this: *anyopaque) *Proxy {
    const f: *(*const [4]Slot) = @ptrCast(@alignCast(this));
    return @fieldParentPtr("sp", f);
}
fn fromSv(this: *anyopaque) *Proxy {
    const f: *(*const [16]Slot) = @ptrCast(@alignCast(this));
    return @fieldParentPtr("sv", f);
}
fn fromFv(this: *anyopaque) *Proxy {
    const f: *(*const [17]Slot) = @ptrCast(@alignCast(this));
    return @fieldParentPtr("fv", f);
}

fn queryProxy(p: *Proxy, iid: ?*const com.GUID, out: ?*?*anyopaque) HRESULT {
    const o = out orelse return api.E_POINTER;
    o.* = null;
    const g = iid orelse return api.E_POINTER;
    const ptr: ?*anyopaque = if (g.eql(ids.IID_IUnknown) or g.eql(ids.IID_IDispatch) or g.eql(ids.IID_IWebBrowser) or g.eql(ids.IID_IWebBrowserApp))
        @ptrCast(&p.app)
    else if (g.eql(ids.IID_IServiceProvider))
        @ptrCast(&p.sp)
    else if (g.eql(ids.IID_IOleWindow) or g.eql(ids.IID_IShellView))
        @ptrCast(&p.sv)
    else if (g.eql(ids.IID_IFolderView))
        @ptrCast(&p.fv)
    else
        null;
    o.* = ptr orelse return com.E_NOINTERFACE;
    p.refs += 1;
    return com.S_OK;
}
fn addRefP(p: *Proxy) u32 {
    p.refs += 1;
    return p.refs;
}
fn releaseP(p: *Proxy) u32 {
    p.refs -= 1;
    const left = p.refs;
    if (left == 0) {
        if (is_windows) if (p.folder) |f| api.CoTaskMemFree(f);
        page.destroy(p);
    }
    return left;
}

fn appQuery(this: *anyopaque, iid: ?*const com.GUID, out: ?*?*anyopaque) callconv(.winapi) HRESULT {
    return queryProxy(fromApp(this), iid, out);
}
fn appAddRef(this: *anyopaque) callconv(.winapi) u32 {
    return addRefP(fromApp(this));
}
fn appRelease(this: *anyopaque) callconv(.winapi) u32 {
    return releaseP(fromApp(this));
}
fn spQuery(this: *anyopaque, iid: ?*const com.GUID, out: ?*?*anyopaque) callconv(.winapi) HRESULT {
    return queryProxy(fromSp(this), iid, out);
}
fn spAddRef(this: *anyopaque) callconv(.winapi) u32 {
    return addRefP(fromSp(this));
}
fn spRelease(this: *anyopaque) callconv(.winapi) u32 {
    return releaseP(fromSp(this));
}
fn svQuery(this: *anyopaque, iid: ?*const com.GUID, out: ?*?*anyopaque) callconv(.winapi) HRESULT {
    return queryProxy(fromSv(this), iid, out);
}
fn svAddRef(this: *anyopaque) callconv(.winapi) u32 {
    return addRefP(fromSv(this));
}
fn svRelease(this: *anyopaque) callconv(.winapi) u32 {
    return releaseP(fromSv(this));
}
fn fvQuery(this: *anyopaque, iid: ?*const com.GUID, out: ?*?*anyopaque) callconv(.winapi) HRESULT {
    return queryProxy(fromFv(this), iid, out);
}
fn fvAddRef(this: *anyopaque) callconv(.winapi) u32 {
    return addRefP(fromFv(this));
}
fn fvRelease(this: *anyopaque) callconv(.winapi) u32 {
    return releaseP(fromFv(this));
}

fn notImpl(_: *anyopaque) callconv(.winapi) HRESULT {
    return api.E_NOTIMPL;
}
fn ok(_: *anyopaque) callconv(.winapi) HRESULT {
    return com.S_OK;
}
fn noInterface(_: *anyopaque, _: ?*const com.GUID, out: ?*?*anyopaque) callconv(.winapi) HRESULT {
    if (out) |o| o.* = null;
    return com.E_NOINTERFACE;
}
fn unknownName(_: *anyopaque) callconv(.winapi) HRESULT {
    return DISP_E_UNKNOWNNAME;
}
fn memberNotFound(_: *anyopaque) callconv(.winapi) HRESULT {
    return DISP_E_MEMBERNOTFOUND;
}
fn getU32Zero(_: *anyopaque, out: ?*u32) callconv(.winapi) HRESULT {
    const o = out orelse return api.E_POINTER;
    o.* = 0;
    return com.S_OK;
}
fn getI32Zero(_: *anyopaque, out: ?*i32) callconv(.winapi) HRESULT {
    const o = out orelse return api.E_POINTER;
    o.* = 0;
    return com.S_OK;
}
fn getI32MinusOne(_: *anyopaque, out: ?*i32) callconv(.winapi) HRESULT {
    const o = out orelse return api.E_POINTER;
    o.* = -1;
    return com.S_OK;
}
fn getFalse(_: *anyopaque, out: ?*i16) callconv(.winapi) HRESULT {
    const o = out orelse return api.E_POINTER;
    o.* = 0;
    return com.S_OK;
}
fn getTrue(_: *anyopaque, out: ?*i16) callconv(.winapi) HRESULT {
    const o = out orelse return api.E_POINTER;
    o.* = -1;
    return com.S_OK;
}
/// An empty BSTR is a null one.
fn getEmptyBstr(_: *anyopaque, out: ?*?*anyopaque) callconv(.winapi) HRESULT {
    const o = out orelse return api.E_POINTER;
    o.* = null;
    return com.S_OK;
}
fn bstr(s: []const u16) ?*anyopaque {
    if (!is_windows) return null;
    var buf: [1024]u16 = undefined;
    const n = @min(s.len, buf.len - 1);
    @memcpy(buf[0..n], s[0..n]);
    buf[n] = 0;
    return @ptrCast(api.SysAllocString(buf[0..n :0].ptr));
}
fn getName(_: *anyopaque, out: ?*?*anyopaque) callconv(.winapi) HRESULT {
    const o = out orelse return api.E_POINTER;
    o.* = bstr(std.unicode.utf8ToUtf16LeStringLiteral("myexplorer"));
    return com.S_OK;
}
fn getFullName(_: *anyopaque, out: ?*?*anyopaque) callconv(.winapi) HRESULT {
    const o = out orelse return api.E_POINTER;
    o.* = null;
    if (!is_windows) return com.S_OK;
    var buf: [1024]u16 = undefined;
    const n = api.GetModuleFileNameW(null, &buf, buf.len);
    o.* = bstr(buf[0..@min(n, buf.len)]);
    return com.S_OK;
}
fn getSelf(this: *anyopaque, out: ?*?*anyopaque) callconv(.winapi) HRESULT {
    const p = fromApp(this);
    const o = out orelse return api.E_POINTER;
    o.* = @ptrCast(&p.app);
    _ = addRefP(p);
    return com.S_OK;
}
fn getHwnd(this: *anyopaque, out: ?*usize) callconv(.winapi) HRESULT {
    const o = out orelse return api.E_POINTER;
    o.* = if (fromApp(this).hwnd) |h| @intFromPtr(h) else 0;
    return com.S_OK;
}
fn queryService(this: *anyopaque, _: ?*const com.GUID, iid: ?*const com.GUID, out: ?*?*anyopaque) callconv(.winapi) HRESULT {
    return queryProxy(fromSp(this), iid, out);
}
fn svGetWindow(this: *anyopaque, out: ?*?api.HWND) callconv(.winapi) HRESULT {
    const o = out orelse return api.E_POINTER;
    o.* = fromSv(this).hwnd;
    return com.S_OK;
}
fn svGetCurrentInfo(_: *anyopaque, out: ?*[2]u32) callconv(.winapi) HRESULT {
    const o = out orelse return api.E_POINTER;
    o.* = .{ 0, 0 };
    return com.S_OK;
}
fn svSelectItem(this: *anyopaque, child: ?api.PIDL, flags: u32) callconv(.winapi) HRESULT {
    return fromSv(this).record(child, flags);
}
fn svGetItemObject(this: *anyopaque, _: u32, iid: ?*const com.GUID, out: ?*?*anyopaque) callconv(.winapi) HRESULT {
    return queryProxy(fromSv(this), iid, out);
}
fn fvGetViewMode(_: *anyopaque, out: ?*u32) callconv(.winapi) HRESULT {
    const o = out orelse return api.E_POINTER;
    o.* = 1;
    return com.S_OK;
}
fn fvItemCount(_: *anyopaque, _: u32, out: ?*i32) callconv(.winapi) HRESULT {
    const o = out orelse return api.E_POINTER;
    o.* = 0;
    return com.S_OK;
}
fn fvItems(_: *anyopaque, _: u32, _: ?*const com.GUID, out: ?*?*anyopaque) callconv(.winapi) HRESULT {
    if (out) |o| o.* = null;
    return com.E_NOINTERFACE;
}
fn fvSelectAndPosition(this: *anyopaque, n: u32, children: ?[*]const ?api.PIDL, _: ?*const anyopaque, flags: u32) callconv(.winapi) HRESULT {
    const list = children orelse return api.E_POINTER;
    const p = fromFv(this);
    for (list[0..n]) |c| {
        const hr = p.record(c, flags);
        if (com.failed(hr)) return hr;
    }
    return com.S_OK;
}

fn slotOf(f: anytype) Slot {
    return @ptrCast(&f);
}

const app_vtbl: [52]Slot = blk: {
    var v: [52]Slot = @splat(slotOf(notImpl));
    v[0] = slotOf(appQuery);
    v[1] = slotOf(appAddRef);
    v[2] = slotOf(appRelease);
    v[3] = slotOf(getU32Zero); // GetTypeInfoCount
    v[5] = slotOf(unknownName); // GetIDsOfNames
    v[6] = slotOf(memberNotFound); // Invoke
    v[12] = slotOf(ok); // Refresh
    v[13] = slotOf(ok); // Refresh2
    v[14] = slotOf(ok); // Stop
    for (15..19) |i| v[i] = slotOf(getSelf); // Application, Parent, Container, Document
    v[19] = slotOf(getTrue); // TopLevelContainer
    v[20] = slotOf(getName); // Type
    for ([_]usize{ 21, 23, 25, 27 }) |i| v[i] = slotOf(getI32Zero); // Left, Top, Width, Height
    v[29] = slotOf(getEmptyBstr); // LocationName
    v[30] = slotOf(getEmptyBstr); // LocationURL
    v[31] = slotOf(getFalse); // Busy
    v[32] = slotOf(ok); // Quit
    v[33] = slotOf(ok); // ClientToWindow
    v[36] = slotOf(getName); // Name
    v[37] = slotOf(getHwnd); // HWND
    v[38] = slotOf(getFullName); // FullName
    v[39] = slotOf(getFullName); // Path
    v[40] = slotOf(getFalse); // Visible
    v[42] = slotOf(getFalse); // StatusBar
    v[44] = slotOf(getEmptyBstr); // StatusText
    v[46] = slotOf(getI32Zero); // ToolBar
    v[48] = slotOf(getFalse); // MenuBar
    v[50] = slotOf(getFalse); // FullScreen
    break :blk v;
};
const sp_vtbl: [4]Slot = .{ slotOf(spQuery), slotOf(spAddRef), slotOf(spRelease), slotOf(queryService) };
const sv_vtbl: [16]Slot = .{
    slotOf(svQuery), slotOf(svAddRef), slotOf(svRelease), slotOf(svGetWindow),
    slotOf(notImpl), // ContextSensitiveHelp
    slotOf(notImpl), // TranslateAccelerator
    slotOf(ok), // EnableModeless
    slotOf(ok), // UIActivate
    slotOf(ok), // Refresh
    slotOf(notImpl), // CreateViewWindow
    slotOf(ok), // DestroyViewWindow
    slotOf(svGetCurrentInfo), slotOf(notImpl), // AddPropertySheetPages
    slotOf(ok), // SaveViewState
    slotOf(svSelectItem),
    slotOf(svGetItemObject),
};
const fv_vtbl: [17]Slot = .{
    slotOf(fvQuery), slotOf(fvAddRef), slotOf(fvRelease), slotOf(fvGetViewMode),
    slotOf(ok), // SetCurrentViewMode
    slotOf(noInterface), // GetFolder
    slotOf(notImpl), // Item
    slotOf(fvItemCount),
    slotOf(fvItems),
    slotOf(getI32MinusOne), // GetSelectionMarkedItem
    slotOf(getI32MinusOne), // GetFocusedItem
    slotOf(notImpl), // GetItemPosition
    slotOf(notImpl), // GetSpacing
    slotOf(notImpl), // GetDefaultSpacing
    slotOf(notImpl), // GetAutoArrange
    slotOf(notImpl), // SelectItem(index)
    slotOf(fvSelectAndPosition),
};

test "the proxy answers its interfaces and records selections once" {
    const gpa = std.testing.allocator;
    const T = struct {
        var clock: i64 = 100;
        fn now() i64 {
            clock += 1;
            return clock;
        }
        // Test ids are pointers to NUL-terminated names.
        fn resolve(a: std.mem.Allocator, _: ?api.PIDL, child: api.PIDL) ?[]u8 {
            const name: [*:0]const u8 = @ptrCast(child);
            return a.dupe(u8, std.mem.span(name)) catch null;
        }
    };
    var cap: Capture = .{ .gpa = gpa, .now_ms = T.now };
    defer cap.deinit();
    const p = try Proxy.create(null, null, &cap, T.resolve);
    const disp = p.dispatch();
    var sv: ?*anyopaque = null;
    try std.testing.expectEqual(com.S_OK, com.call(disp, 0, .{ &ids.IID_IServiceProvider, &sv }));
    var view: ?*anyopaque = null;
    try std.testing.expectEqual(com.S_OK, com.call(sv.?, 3, .{ &ids.IID_IUnknown, &ids.IID_IShellView, &view }));
    var fv: ?*anyopaque = null;
    try std.testing.expectEqual(com.S_OK, com.call(disp, 0, .{ &ids.IID_IFolderView, &fv }));
    const a: [*:0]const u8 = "C:\\x\\a.txt";
    const b: [*:0]const u8 = "C:\\x\\b.txt";
    // A deselect-only call is ignored; A is recorded once.
    try std.testing.expectEqual(com.S_OK, com.call(view.?, 14, .{ @as(?api.PIDL, null), @as(u32, 0) }));
    try std.testing.expectEqual(com.S_OK, com.call(view.?, 14, .{ @as(?api.PIDL, @ptrCast(@constCast(a))), SVSI_SELECT }));
    const both = [_]?api.PIDL{ @ptrCast(@constCast(a)), @ptrCast(@constCast(b)) };
    try std.testing.expectEqual(com.S_OK, com.call(fv.?, 16, .{ @as(u32, 2), &both, @as(?*const anyopaque, null), SVSI_SELECT | SVSI_ENSUREVISIBLE }));
    try std.testing.expectEqual(@as(usize, 2), cap.items.items.len);
    try std.testing.expectEqualStrings("C:\\x\\b.txt", cap.items.items[1]);
    var mode: u32 = 0;
    try std.testing.expectEqual(com.S_OK, com.call(fv.?, 3, .{&mode}));
    try std.testing.expectEqual(@as(u32, 1), mode);
    var top: i16 = 0;
    try std.testing.expectEqual(com.S_OK, com.call(disp, 19, .{&top}));
    try std.testing.expectEqual(@as(i16, -1), top);
    try std.testing.expectEqual(api.E_NOTIMPL, com.call(disp, 7, .{}));
    com.release(view);
    com.release(sv);
    com.release(fv);
    try std.testing.expectEqual(@as(u32, 1), p.refs);
    com.release(disp);
}
