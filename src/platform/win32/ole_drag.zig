//! COM servers for dragging files out to other apps (VeloFiles'
//! drag_out.rs): an IDataObject offering CF_HDROP and an IDropSource that
//! drops when the left button goes up and gives up on Escape. Patterned on
//! myzig's oledrag.zig (MIT, hunghg255). Objects are refcounted on the
//! page allocator; COM's last Release frees them.
const std = @import("std");
const builtin = @import("builtin");
const com = @import("com.zig");
const api = @import("shell_api.zig");
const ids = @import("shell_guids.zig");

const Allocator = std.mem.Allocator;
const HRESULT = com.HRESULT;
const is_windows = builtin.os.tag == .windows;
const page = std.heap.page_allocator;

/// CF_HDROP bytes: a 20-byte DROPFILES header (pFiles = 20, fWide = 1)
/// then each path as UTF-16, NUL-separated, double-NUL at the end.
pub fn buildDropFiles(gpa: Allocator, paths: []const []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    const header = [_]u32{ 20, 0, 0, 0, 1 };
    for (header) |v| try out.appendSlice(gpa, std.mem.asBytes(&std.mem.nativeToLittle(u32, v)));
    for (paths) |p| {
        const w = try std.unicode.wtf8ToWtf16LeAlloc(gpa, p);
        defer gpa.free(w);
        for (w) |u| try out.appendSlice(gpa, std.mem.asBytes(&std.mem.nativeToLittle(u16, u)));
        try out.appendSlice(gpa, &.{ 0, 0 });
    }
    try out.appendSlice(gpa, &.{ 0, 0 });
    return out.toOwnedSlice(gpa);
}

/// IDataObject with one format, CF_HDROP in an HGLOBAL.
pub const HdropDataObject = extern struct {
    vtbl: *const Vtbl = &vtbl_shared,
    refs: std.atomic.Value(u32) = .init(1),
    bytes_ptr: [*]u8,
    bytes_len: usize,

    const P = ?*anyopaque;
    const Vtbl = extern struct {
        query: *const fn (*HdropDataObject, *const com.GUID, *?*anyopaque) callconv(.winapi) HRESULT = query,
        add_ref: *const fn (*HdropDataObject) callconv(.winapi) u32 = addRef,
        release: *const fn (*HdropDataObject) callconv(.winapi) u32 = release,
        get_data: *const fn (*HdropDataObject, ?*const api.FORMATETC, *api.STGMEDIUM) callconv(.winapi) HRESULT = getData,
        get_data_here: *const fn (*HdropDataObject, ?*const api.FORMATETC, P) callconv(.winapi) HRESULT = getDataHere,
        query_get_data: *const fn (*HdropDataObject, ?*const api.FORMATETC) callconv(.winapi) HRESULT = queryGetData,
        canonical: *const fn (*HdropDataObject, P, ?*api.FORMATETC) callconv(.winapi) HRESULT = canonical,
        set_data: *const fn (*HdropDataObject, P, P, i32) callconv(.winapi) HRESULT = setData,
        enum_format: *const fn (*HdropDataObject, u32, *?*anyopaque) callconv(.winapi) HRESULT = enumFormat,
        dadvise: *const fn (*HdropDataObject, P, u32, P, ?*u32) callconv(.winapi) HRESULT = dadvise,
        dunadvise: *const fn (*HdropDataObject, u32) callconv(.winapi) HRESULT = dunadvise,
        enum_dadvise: *const fn (*HdropDataObject, *?*anyopaque) callconv(.winapi) HRESULT = enumDadvise,
    };
    const vtbl_shared: Vtbl = .{};

    pub fn create(paths: []const []const u8) !*HdropDataObject {
        const data = try buildDropFiles(page, paths);
        errdefer page.free(data);
        const o = try page.create(HdropDataObject);
        o.* = .{ .bytes_ptr = data.ptr, .bytes_len = data.len };
        return o;
    }

    pub fn object(o: *HdropDataObject) com.Object {
        return @ptrCast(o);
    }

    pub fn bytes(o: *const HdropDataObject) []const u8 {
        return o.bytes_ptr[0..o.bytes_len];
    }

    /// VeloFiles' validate_format, as an HRESULT.
    pub fn validate(f: ?*const api.FORMATETC) HRESULT {
        const fmt = f orelse return api.DV_E_FORMATETC;
        if (fmt.cfFormat != api.CF_HDROP) return api.DV_E_FORMATETC;
        if (fmt.dwAspect != api.DVASPECT_CONTENT) return api.DV_E_DVASPECT;
        if (fmt.lindex != -1) return api.DV_E_LINDEX;
        if (fmt.tymed & api.TYMED_HGLOBAL == 0) return api.DV_E_TYMED;
        return com.S_OK;
    }

    fn query(o: *HdropDataObject, iid: *const com.GUID, out: *?*anyopaque) callconv(.winapi) HRESULT {
        if (iid.eql(ids.IID_IUnknown) or iid.eql(ids.IID_IDataObject)) {
            out.* = o;
            _ = addRef(o);
            return com.S_OK;
        }
        out.* = null;
        return com.E_NOINTERFACE;
    }
    fn addRef(o: *HdropDataObject) callconv(.winapi) u32 {
        return o.refs.fetchAdd(1, .monotonic) + 1;
    }
    fn release(o: *HdropDataObject) callconv(.winapi) u32 {
        const left = o.refs.fetchSub(1, .acq_rel) - 1;
        if (left == 0) {
            page.free(o.bytes_ptr[0..o.bytes_len]);
            page.destroy(o);
        }
        return left;
    }
    fn getData(o: *HdropDataObject, f: ?*const api.FORMATETC, m: *api.STGMEDIUM) callconv(.winapi) HRESULT {
        const v = validate(f);
        if (v != com.S_OK) return v;
        if (!is_windows) return api.E_NOTIMPL;
        const b = o.bytes();
        const mem = @import("win32.zig").GlobalAlloc(api.GMEM_MOVEABLE | api.GMEM_ZEROINIT, b.len) orelse return api.E_OUTOFMEMORY;
        const p: [*]u8 = @ptrCast(@import("win32.zig").GlobalLock(mem) orelse {
            _ = api.GlobalFree(mem);
            return api.E_OUTOFMEMORY;
        });
        @memcpy(p[0..b.len], b);
        _ = @import("win32.zig").GlobalUnlock(mem);
        m.* = .{ .tymed = api.TYMED_HGLOBAL, .hGlobal = mem, .pUnkForRelease = null };
        return com.S_OK;
    }
    fn getDataHere(_: *HdropDataObject, _: ?*const api.FORMATETC, _: P) callconv(.winapi) HRESULT {
        return api.E_NOTIMPL;
    }
    fn queryGetData(_: *HdropDataObject, f: ?*const api.FORMATETC) callconv(.winapi) HRESULT {
        return validate(f);
    }
    fn canonical(_: *HdropDataObject, _: P, out: ?*api.FORMATETC) callconv(.winapi) HRESULT {
        if (out) |o| o.ptd = null;
        return api.E_NOTIMPL;
    }
    fn setData(_: *HdropDataObject, _: P, _: P, _: i32) callconv(.winapi) HRESULT {
        return api.E_NOTIMPL;
    }
    fn enumFormat(_: *HdropDataObject, dir: u32, out: *?*anyopaque) callconv(.winapi) HRESULT {
        out.* = null;
        if (dir != 1) return api.E_NOTIMPL; // DATADIR_GET
        if (!is_windows) return api.E_NOTIMPL;
        const fmt = [_]api.FORMATETC{.{ .cfFormat = api.CF_HDROP }};
        var e: ?com.Object = null;
        const hr = api.SHCreateStdEnumFmtEtc(1, &fmt, &e);
        out.* = e;
        return hr;
    }
    fn dadvise(_: *HdropDataObject, _: P, _: u32, _: P, _: ?*u32) callconv(.winapi) HRESULT {
        return api.OLE_E_ADVISENOTSUPPORTED;
    }
    fn dunadvise(_: *HdropDataObject, _: u32) callconv(.winapi) HRESULT {
        return api.OLE_E_ADVISENOTSUPPORTED;
    }
    fn enumDadvise(_: *HdropDataObject, out: *?*anyopaque) callconv(.winapi) HRESULT {
        out.* = null;
        return api.OLE_E_ADVISENOTSUPPORTED;
    }
};

/// IDropSource: drops when the left button is up, cancels on Escape;
/// remembers whether the user let go (VeloFiles' ExplorerDropSource).
pub const DropSource = extern struct {
    vtbl: *const Vtbl = &vtbl_shared,
    refs: std.atomic.Value(u32) = .init(1),
    user_dropped: std.atomic.Value(bool) = .init(false),

    const Vtbl = extern struct {
        query: *const fn (*DropSource, *const com.GUID, *?*anyopaque) callconv(.winapi) HRESULT = query,
        add_ref: *const fn (*DropSource) callconv(.winapi) u32 = addRef,
        release: *const fn (*DropSource) callconv(.winapi) u32 = release,
        query_continue: *const fn (*DropSource, i32, u32) callconv(.winapi) HRESULT = queryContinue,
        give_feedback: *const fn (*DropSource, u32) callconv(.winapi) HRESULT = giveFeedback,
    };
    const vtbl_shared: Vtbl = .{};

    pub fn create() !*DropSource {
        const s = try page.create(DropSource);
        s.* = .{};
        return s;
    }

    pub fn object(s: *DropSource) com.Object {
        return @ptrCast(s);
    }

    fn query(s: *DropSource, iid: *const com.GUID, out: *?*anyopaque) callconv(.winapi) HRESULT {
        if (iid.eql(ids.IID_IUnknown) or iid.eql(ids.IID_IDropSource)) {
            out.* = s;
            _ = addRef(s);
            return com.S_OK;
        }
        out.* = null;
        return com.E_NOINTERFACE;
    }
    fn addRef(s: *DropSource) callconv(.winapi) u32 {
        return s.refs.fetchAdd(1, .monotonic) + 1;
    }
    fn release(s: *DropSource) callconv(.winapi) u32 {
        const left = s.refs.fetchSub(1, .acq_rel) - 1;
        if (left == 0) page.destroy(s);
        return left;
    }
    fn queryContinue(s: *DropSource, escape: i32, keys: u32) callconv(.winapi) HRESULT {
        if (escape != 0) {
            s.user_dropped.store(false, .monotonic);
            return api.DRAGDROP_S_CANCEL;
        }
        if (keys & api.MK_LBUTTON == 0) {
            s.user_dropped.store(true, .monotonic);
            return api.DRAGDROP_S_DROP;
        }
        return com.S_OK;
    }
    fn giveFeedback(_: *DropSource, _: u32) callconv(.winapi) HRESULT {
        return api.DRAGDROP_S_USEDEFAULTCURSORS;
    }
};

test "DROPFILES header and double-NUL UTF-16 payload" {
    const gpa = std.testing.allocator;
    const b = try buildDropFiles(gpa, &.{"C:\\a.txt"});
    defer gpa.free(b);
    try std.testing.expectEqual(@as(u32, 20), std.mem.readInt(u32, b[0..4], .little));
    try std.testing.expectEqual(@as(u32, 1), std.mem.readInt(u32, b[16..20], .little));
    const expect = std.unicode.utf8ToUtf16LeStringLiteral("C:\\a.txt");
    for (expect, 0..) |u, i| try std.testing.expectEqual(u, std.mem.readInt(u16, b[20 + i * 2 ..][0..2], .little));
    try std.testing.expectEqual(@as(usize, 20 + (expect.len + 2) * 2), b.len);
}

test "the data object validates CF_HDROP requests" {
    const o = try HdropDataObject.create(&.{ "C:\\Temp\\hello.txt", "D:\\文档\\测试.png" });
    const obj = o.object();
    try std.testing.expectEqual(com.S_OK, com.call(obj, 5, .{&api.FORMATETC{ .cfFormat = api.CF_HDROP }}));
    try std.testing.expectEqual(api.DV_E_FORMATETC, com.call(obj, 5, .{&api.FORMATETC{ .cfFormat = 13 }}));
    try std.testing.expectEqual(api.DV_E_LINDEX, com.call(obj, 5, .{&api.FORMATETC{ .cfFormat = api.CF_HDROP, .lindex = 0 }}));
    try std.testing.expectEqual(api.DV_E_TYMED, com.call(obj, 5, .{&api.FORMATETC{ .cfFormat = api.CF_HDROP, .tymed = 4 }}));
    try std.testing.expectEqual(api.DV_E_DVASPECT, com.call(obj, 5, .{&api.FORMATETC{ .cfFormat = api.CF_HDROP, .dwAspect = 4 }}));
    var out: ?*anyopaque = null;
    try std.testing.expectEqual(com.S_OK, com.call(obj, 0, .{ &ids.IID_IDataObject, &out }));
    com.release(out);
    try std.testing.expectEqual(com.E_NOINTERFACE, com.call(obj, 0, .{ &ids.IID_IDropSource, &out }));
    com.release(obj);
}

test "the drop source drops on button up and cancels on Escape" {
    const s = try DropSource.create();
    const o = s.object();
    try std.testing.expectEqual(com.S_OK, com.call(o, 3, .{ @as(i32, 0), api.MK_LBUTTON }));
    try std.testing.expectEqual(api.DRAGDROP_S_DROP, com.call(o, 3, .{ @as(i32, 0), @as(u32, 0) }));
    try std.testing.expect(s.user_dropped.load(.monotonic));
    try std.testing.expectEqual(api.DRAGDROP_S_CANCEL, com.call(o, 3, .{ @as(i32, 1), api.MK_LBUTTON }));
    try std.testing.expect(!s.user_dropped.load(.monotonic));
    try std.testing.expectEqual(api.DRAGDROP_S_USEDEFAULTCURSORS, com.call(o, 4, .{@as(u32, 1)}));
    com.release(o);
}
