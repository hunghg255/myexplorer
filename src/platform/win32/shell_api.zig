//! Win32 functions, structures and constants for core/shell (VeloFiles'
//! os-shell): shell32, ole32, oleaut32, user32 menus, gdi32 bitmaps,
//! kernel32 volumes and processes, advapi32 tokens. Declared directly from
//! the SDK headers (shellapi.h, shlobj_core.h, shobjidl_core.h, winuser.h,
//! wingdi.h, fileapi.h, securitybaseapi.h); callers check the OS first.
const std = @import("std");
const com = @import("com.zig");
const w32 = @import("win32.zig");

pub const HRESULT = com.HRESULT;
pub const HWND = w32.HWND;
pub const BOOL = w32.BOOL;
pub const WPARAM = w32.WPARAM;
pub const LPARAM = w32.LPARAM;
pub const LRESULT = w32.LRESULT;
pub const POINT = w32.POINT;
pub const HANDLE = *anyopaque;
pub const HMENU = *opaque {};
pub const HBITMAP = *anyopaque;
pub const HICON = *anyopaque;
pub const HDC = *anyopaque;
pub const HMODULE = *anyopaque;
/// An ITEMIDLIST: a shell item's id, owned by COM's allocator.
pub const PIDL = *anyopaque;

pub const S_FALSE: HRESULT = 1;
pub const E_NOTIMPL: HRESULT = @bitCast(@as(u32, 0x80004001));
pub const E_POINTER: HRESULT = @bitCast(@as(u32, 0x80004003));
pub const E_ABORT: HRESULT = @bitCast(@as(u32, 0x80004004));
pub const E_OUTOFMEMORY: HRESULT = @bitCast(@as(u32, 0x8007000E));
pub const E_UNEXPECTED: HRESULT = @bitCast(@as(u32, 0x8000FFFF));
pub const RPC_E_CHANGED_MODE: HRESULT = @bitCast(@as(u32, 0x80010106));
/// HRESULT_FROM_WIN32(ERROR_CANCELLED).
pub const HRESULT_CANCELLED: HRESULT = @bitCast(@as(u32, 0x800704C7));

pub const COINIT_APARTMENTTHREADED: u32 = 0x2;
pub const COINIT_DISABLE_OLE1DDE: u32 = 0x4;
pub const CLSCTX_INPROC_SERVER: u32 = 0x1;
pub const CLSCTX_LOCAL_SERVER: u32 = 0x4;
pub const CLSCTX_ALL: u32 = 0x17;
pub const STGM_READ: u32 = 0;
pub const SIGDN_NORMALDISPLAY: u32 = 0;
pub const SIGDN_FILESYSPATH: u32 = 0x80058000;

pub const SW_SHOWNORMAL: i32 = 1;
pub const SEE_MASK_INVOKEIDLIST: u32 = 0x0000000C;
pub const SEE_MASK_NOASYNC: u32 = 0x00000100;

pub const SHELLEXECUTEINFOW = extern struct {
    cbSize: u32 = @sizeOf(SHELLEXECUTEINFOW),
    fMask: u32 = 0,
    hwnd: ?HWND = null,
    lpVerb: ?[*:0]const u16 = null,
    lpFile: ?[*:0]const u16 = null,
    lpParameters: ?[*:0]const u16 = null,
    lpDirectory: ?[*:0]const u16 = null,
    nShow: i32 = SW_SHOWNORMAL,
    hInstApp: ?*anyopaque = null,
    lpIDList: ?*anyopaque = null,
    lpClass: ?[*:0]const u16 = null,
    hkeyClass: ?*anyopaque = null,
    dwHotKey: u32 = 0,
    hIcon: ?*anyopaque = null,
    hProcess: ?HANDLE = null,
};

pub const SHFILEINFOW = extern struct {
    hIcon: ?HICON = null,
    iIcon: i32 = 0,
    dwAttributes: u32 = 0,
    szDisplayName: [260]u16 = @splat(0),
    szTypeName: [80]u16 = @splat(0),
};
pub const SHGFI_ICON: u32 = 0x100;
pub const SHGFI_LARGEICON: u32 = 0x0;
pub const SHGFI_SMALLICON: u32 = 0x1;
pub const SHGFI_USEFILEATTRIBUTES: u32 = 0x10;

pub const ICONINFO = extern struct { fIcon: BOOL = 0, xHotspot: u32 = 0, yHotspot: u32 = 0, hbmMask: ?HBITMAP = null, hbmColor: ?HBITMAP = null };
pub const BITMAP = extern struct { bmType: i32 = 0, bmWidth: i32 = 0, bmHeight: i32 = 0, bmWidthBytes: i32 = 0, bmPlanes: u16 = 0, bmBitsPixel: u16 = 0, bmBits: ?*anyopaque = null };
pub const BITMAPINFOHEADER = w32.BITMAPINFOHEADER;
/// BITMAPINFO with room for a colour table (GetDIBits may write one).
pub const BITMAPINFO = extern struct { header: BITMAPINFOHEADER, colors: [256]u32 = @splat(0) };

pub const MENUITEMINFOW = extern struct {
    cbSize: u32 = @sizeOf(MENUITEMINFOW),
    fMask: u32 = 0,
    fType: u32 = 0,
    fState: u32 = 0,
    wID: u32 = 0,
    hSubMenu: ?HMENU = null,
    hbmpChecked: ?HBITMAP = null,
    hbmpUnchecked: ?HBITMAP = null,
    dwItemData: usize = 0,
    dwTypeData: ?[*]u16 = null,
    cch: u32 = 0,
    hbmpItem: ?HBITMAP = null,
};
pub const MIIM_STATE: u32 = 0x1;
pub const MIIM_ID: u32 = 0x2;
pub const MIIM_SUBMENU: u32 = 0x4;
pub const MIIM_CHECKMARKS: u32 = 0x8;
pub const MIIM_STRING: u32 = 0x40;
pub const MIIM_BITMAP: u32 = 0x80;
pub const MIIM_FTYPE: u32 = 0x100;
pub const MFT_OWNERDRAW: u32 = 0x100;
pub const MFT_SEPARATOR: u32 = 0x800;
pub const MFS_DISABLED: u32 = 0x3;
pub const MFS_CHECKED: u32 = 0x8;
pub const TPM_RIGHTBUTTON: u32 = 0x2;
pub const TPM_RETURNCMD: u32 = 0x100;
pub const WM_NULL: u32 = 0x0000;
pub const WM_DRAWITEM: u32 = 0x002B;
pub const WM_MEASUREITEM: u32 = 0x002C;
pub const WM_CANCELMODE: u32 = 0x001F;
pub const WM_INITMENUPOPUP: u32 = 0x0117;
pub const WM_MENUCHAR: u32 = 0x0120;
pub const WM_TIMER: u32 = 0x0113;

// IContextMenu (shobjidl_core.h)
pub const CMF_NORMAL: u32 = 0x0;
pub const CMF_EXPLORE: u32 = 0x4;
pub const CMF_CANRENAME: u32 = 0x10;
pub const CMF_EXTENDEDVERBS: u32 = 0x100;
pub const GCS_VERBW: u32 = 0x4;
pub const CMIC_MASK_UNICODE: u32 = 0x4000;
pub const CMIC_MASK_PTINVOKE: u32 = 0x20000000;

pub const CMINVOKECOMMANDINFOEX = extern struct {
    cbSize: u32 = @sizeOf(CMINVOKECOMMANDINFOEX),
    fMask: u32 = 0,
    hwnd: ?HWND = null,
    lpVerb: usize = 0,
    lpParameters: ?[*:0]const u8 = null,
    lpDirectory: ?[*:0]const u8 = null,
    nShow: i32 = SW_SHOWNORMAL,
    dwHotKey: u32 = 0,
    hIcon: ?HANDLE = null,
    lpTitle: ?[*:0]const u8 = null,
    lpVerbW: usize = 0,
    lpParametersW: ?[*:0]const u16 = null,
    lpDirectoryW: ?[*:0]const u16 = null,
    lpTitleW: ?[*:0]const u16 = null,
    ptInvoke: POINT = .{},
};

pub const DEFCONTEXTMENU = extern struct {
    hwnd: ?HWND,
    pcmcb: ?*anyopaque = null,
    pidlFolder: ?PIDL = null,
    psf: ?*anyopaque,
    cidl: u32,
    apidl: [*]const PIDL,
    punkAssociationInfo: ?*anyopaque = null,
    cKeys: u32 = 0,
    aKeys: ?*anyopaque = null,
};

// IExplorerCommand (shobjidl_core.h)
pub const ECS_DISABLED: u32 = 0x1;
pub const ECS_HIDDEN: u32 = 0x2;
pub const ECF_HASSUBCOMMANDS: u32 = 0x1;
pub const ECF_HIDELABEL: u32 = 0x2;
pub const ECF_ISSEPARATOR: u32 = 0x8;

// OLE data transfer (objidl.h, shlobj_core.h)
pub const CF_HDROP: u16 = 15;
pub const TYMED_HGLOBAL: u32 = 1;
pub const DVASPECT_CONTENT: u32 = 1;
pub const FORMATETC = extern struct { cfFormat: u16, ptd: ?*anyopaque = null, dwAspect: u32 = DVASPECT_CONTENT, lindex: i32 = -1, tymed: u32 = TYMED_HGLOBAL };
pub const STGMEDIUM = extern struct { tymed: u32, hGlobal: ?*anyopaque, pUnkForRelease: ?*anyopaque };
pub const GMEM_MOVEABLE: u32 = 0x2;
pub const GMEM_ZEROINIT: u32 = 0x40;
pub const DROPEFFECT_NONE: u32 = 0;
pub const DROPEFFECT_COPY: u32 = 1;
pub const DROPEFFECT_MOVE: u32 = 2;
pub const DROPEFFECT_LINK: u32 = 4;
pub const DRAGDROP_S_DROP: HRESULT = 0x00040100;
pub const DRAGDROP_S_CANCEL: HRESULT = 0x00040101;
pub const DRAGDROP_S_USEDEFAULTCURSORS: HRESULT = 0x00040102;
pub const DV_E_FORMATETC: HRESULT = @bitCast(@as(u32, 0x80040064));
pub const DV_E_LINDEX: HRESULT = @bitCast(@as(u32, 0x80040068));
pub const DV_E_TYMED: HRESULT = @bitCast(@as(u32, 0x80040069));
pub const DV_E_DVASPECT: HRESULT = @bitCast(@as(u32, 0x8004006B));
pub const OLE_E_ADVISENOTSUPPORTED: HRESULT = @bitCast(@as(u32, 0x80040003));
pub const MK_LBUTTON: u32 = 0x1;
pub const VK_LBUTTON: i32 = 0x01;

/// VARIANT (oaidl.h), 24 bytes on 64-bit Windows.
pub const VARIANT = extern struct { vt: u16 = 0, r1: u16 = 0, r2: u16 = 0, r3: u16 = 0, data: [2]usize = .{ 0, 0 } };
pub const VT_UI1: u16 = 17;
pub const VT_ARRAY: u16 = 0x2000;

pub const LOGFONTW = extern struct {
    lfHeight: i32 = 0,
    lfWidth: i32 = 0,
    lfEscapement: i32 = 0,
    lfOrientation: i32 = 0,
    lfWeight: i32 = 0,
    lfItalic: u8 = 0,
    lfUnderline: u8 = 0,
    lfStrikeOut: u8 = 0,
    lfCharSet: u8 = 0,
    lfOutPrecision: u8 = 0,
    lfClipPrecision: u8 = 0,
    lfQuality: u8 = 0,
    lfPitchAndFamily: u8 = 0,
    lfFaceName: [32]u16 = @splat(0),
};
pub const DEFAULT_CHARSET: u8 = 1;
pub const FONTENUMPROCW = *const fn (lf: *const LOGFONTW, tm: ?*const anyopaque, kind: u32, lp: LPARAM) callconv(.winapi) i32;

pub const SIZE = extern struct { cx: i32, cy: i32 };

// shell32
pub extern "shell32" fn SHGetFileInfoW(path: [*:0]const u16, attrs: u32, info: *SHFILEINFOW, size: u32, flags: u32) callconv(.winapi) usize;
pub extern "shell32" fn ShellExecuteExW(info: *SHELLEXECUTEINFOW) callconv(.winapi) BOOL;
pub extern "shell32" fn SHParseDisplayName(name: [*:0]const u16, bc: ?*anyopaque, pidl: *?PIDL, sfgao_in: u32, sfgao_out: ?*u32) callconv(.winapi) HRESULT;
pub extern "shell32" fn SHBindToObject(sf: ?*anyopaque, pidl: PIDL, bc: ?*anyopaque, iid: *const com.GUID, out: *?com.Object) callconv(.winapi) HRESULT;
pub extern "shell32" fn SHBindToParent(pidl: PIDL, iid: *const com.GUID, out: *?com.Object, last: ?*?PIDL) callconv(.winapi) HRESULT;
pub extern "shell32" fn SHGetDesktopFolder(out: *?com.Object) callconv(.winapi) HRESULT;
pub extern "shell32" fn SHCreateDefaultContextMenu(dcm: *const DEFCONTEXTMENU, iid: *const com.GUID, out: *?com.Object) callconv(.winapi) HRESULT;
pub extern "shell32" fn ILFindLastID(pidl: PIDL) callconv(.winapi) PIDL;
pub extern "shell32" fn ILCreateFromPathW(path: [*:0]const u16) callconv(.winapi) ?PIDL;
pub extern "shell32" fn ILFree(pidl: ?PIDL) callconv(.winapi) void;
pub extern "shell32" fn ILCombine(a: ?PIDL, b: ?PIDL) callconv(.winapi) ?PIDL;
pub extern "shell32" fn ILGetSize(pidl: ?PIDL) callconv(.winapi) u32;
pub extern "shell32" fn ILIsEqual(a: PIDL, b: PIDL) callconv(.winapi) BOOL;
pub extern "shell32" fn SHOpenFolderAndSelectItems(folder: PIDL, n: u32, items: ?[*]const PIDL, flags: u32) callconv(.winapi) HRESULT;
pub extern "shell32" fn SHCreateItemFromParsingName(path: [*:0]const u16, bc: ?*anyopaque, iid: *const com.GUID, out: *?com.Object) callconv(.winapi) HRESULT;
pub extern "shell32" fn SHCreateItemFromIDList(pidl: PIDL, iid: *const com.GUID, out: *?com.Object) callconv(.winapi) HRESULT;
pub extern "shell32" fn SHCreateShellItemArrayFromIDLists(n: u32, ids: [*]const PIDL, out: *?com.Object) callconv(.winapi) HRESULT;
pub extern "shell32" fn SHCreateDataObject(folder: ?PIDL, n: u32, children: ?[*]const PIDL, inner: ?*anyopaque, iid: *const com.GUID, out: *?com.Object) callconv(.winapi) HRESULT;
pub extern "shell32" fn SHCreateStdEnumFmtEtc(n: u32, fmts: [*]const FORMATETC, out: *?com.Object) callconv(.winapi) HRESULT;
pub extern "shell32" fn SHDoDragDrop(hwnd: ?HWND, data: *anyopaque, source: ?*anyopaque, ok: u32, effect: *u32) callconv(.winapi) HRESULT;
pub extern "shell32" fn SHEmptyRecycleBinW(hwnd: ?HWND, root: ?[*:0]const u16, flags: u32) callconv(.winapi) HRESULT;
pub extern "shell32" fn SHChangeNotify(event: i32, flags: u32, a: ?*const anyopaque, b: ?*const anyopaque) callconv(.winapi) void;
pub extern "shell32" fn ExtractIconExW(file: [*:0]const u16, index: i32, large: ?*?HICON, small: ?*?HICON, n: u32) callconv(.winapi) u32;
pub extern "shell32" fn DragQueryFileW(drop: *anyopaque, index: u32, file: ?[*]u16, size: u32) callconv(.winapi) u32;
pub extern "shlwapi" fn SHLoadIndirectString(src: [*:0]const u16, out: [*]u16, n: u32, reserved: ?*anyopaque) callconv(.winapi) HRESULT;

// ole32 / oleaut32
pub extern "ole32" fn OleInitialize(reserved: ?*anyopaque) callconv(.winapi) HRESULT;
pub extern "ole32" fn OleUninitialize() callconv(.winapi) void;
pub extern "ole32" fn CoUninitialize() callconv(.winapi) void;
pub extern "ole32" fn CoCreateInstance(clsid: *const com.GUID, outer: ?*anyopaque, ctx: u32, iid: *const com.GUID, out: *?com.Object) callconv(.winapi) HRESULT;
pub extern "ole32" fn CoTaskMemFree(p: ?*anyopaque) callconv(.winapi) void;
pub extern "ole32" fn DoDragDrop(data: *anyopaque, source: *anyopaque, ok: u32, effect: *u32) callconv(.winapi) HRESULT;
pub extern "ole32" fn ReleaseStgMedium(m: *STGMEDIUM) callconv(.winapi) void;
pub extern "oleaut32" fn SysAllocString(s: ?[*:0]const u16) callconv(.winapi) ?[*:0]u16;
pub extern "oleaut32" fn SafeArrayCreateVector(vt: u16, lbound: i32, n: u32) callconv(.winapi) ?*anyopaque;
pub extern "oleaut32" fn SafeArrayAccessData(sa: *anyopaque, data: *?*anyopaque) callconv(.winapi) HRESULT;
pub extern "oleaut32" fn SafeArrayUnaccessData(sa: *anyopaque) callconv(.winapi) HRESULT;
pub extern "oleaut32" fn VariantClear(v: *VARIANT) callconv(.winapi) HRESULT;

// user32
pub extern "user32" fn CreatePopupMenu() callconv(.winapi) ?HMENU;
pub extern "user32" fn DestroyMenu(m: HMENU) callconv(.winapi) BOOL;
pub extern "user32" fn GetMenuItemCount(m: HMENU) callconv(.winapi) i32;
pub extern "user32" fn GetMenuItemInfoW(m: HMENU, item: u32, by_pos: BOOL, info: *MENUITEMINFOW) callconv(.winapi) BOOL;
pub extern "user32" fn TrackPopupMenuEx(m: HMENU, flags: u32, x: i32, y: i32, hwnd: HWND, params: ?*anyopaque) callconv(.winapi) i32;
pub extern "user32" fn GetCursorPos(p: *POINT) callconv(.winapi) BOOL;
pub extern "user32" fn GetDC(hwnd: ?HWND) callconv(.winapi) ?HDC;
pub extern "user32" fn ReleaseDC(hwnd: ?HWND, dc: HDC) callconv(.winapi) i32;
pub extern "user32" fn GetIconInfo(icon: HICON, info: *ICONINFO) callconv(.winapi) BOOL;
pub extern "user32" fn DestroyIcon(icon: HICON) callconv(.winapi) BOOL;
pub extern "user32" fn SystemParametersInfoW(action: u32, param: u32, pv: ?*anyopaque, ini: u32) callconv(.winapi) BOOL;
pub extern "user32" fn GetAsyncKeyState(vk: i32) callconv(.winapi) i16;
pub extern "user32" fn GetWindowThreadProcessId(hwnd: HWND, pid: ?*u32) callconv(.winapi) u32;
pub extern "user32" fn AttachThreadInput(a: u32, b: u32, attach: BOOL) callconv(.winapi) BOOL;
pub extern "user32" fn SendMessageTimeoutW(hwnd: HWND, msg: u32, wp: WPARAM, lp: LPARAM, flags: u32, ms: u32, result: ?*usize) callconv(.winapi) LRESULT;
pub extern "user32" fn AllowSetForegroundWindow(pid: u32) callconv(.winapi) BOOL;
pub extern "user32" fn RegisterClipboardFormatW(name: [*:0]const u16) callconv(.winapi) u32;
pub extern "user32" fn IsClipboardFormatAvailable(format: u32) callconv(.winapi) BOOL;

// gdi32
pub extern "gdi32" fn GetObjectW(h: *anyopaque, size: i32, out: ?*anyopaque) callconv(.winapi) i32;
pub extern "gdi32" fn GetDIBits(dc: HDC, bm: HBITMAP, start: u32, lines: u32, bits: ?*anyopaque, info: *BITMAPINFO, usage: u32) callconv(.winapi) i32;
pub extern "gdi32" fn DeleteObject(h: *anyopaque) callconv(.winapi) BOOL;
pub extern "gdi32" fn EnumFontFamiliesExW(dc: HDC, lf: *LOGFONTW, proc: FONTENUMPROCW, lp: LPARAM, flags: u32) callconv(.winapi) i32;

// kernel32
pub extern "kernel32" fn GetLastError() callconv(.winapi) u32;
pub extern "kernel32" fn GetCurrentThreadId() callconv(.winapi) u32;
pub extern "kernel32" fn GetCurrentProcessId() callconv(.winapi) u32;
pub extern "kernel32" fn GetCurrentProcess() callconv(.winapi) HANDLE;
pub extern "kernel32" fn CloseHandle(h: HANDLE) callconv(.winapi) BOOL;
pub extern "kernel32" fn LocalFree(p: ?*anyopaque) callconv(.winapi) ?*anyopaque;
pub extern "kernel32" fn GlobalFree(p: *anyopaque) callconv(.winapi) ?*anyopaque;
pub extern "kernel32" fn GlobalSize(p: *anyopaque) callconv(.winapi) usize;
pub extern "kernel32" fn Sleep(ms: u32) callconv(.winapi) void;
pub extern "kernel32" fn LoadLibraryW(name: [*:0]const u16) callconv(.winapi) ?HMODULE;
pub extern "kernel32" fn LoadLibraryExW(name: [*:0]const u16, file: ?HANDLE, flags: u32) callconv(.winapi) ?HMODULE;
pub extern "kernel32" fn GetProcAddress(m: HMODULE, name: usize) callconv(.winapi) ?*const anyopaque;
pub extern "kernel32" fn GetModuleHandleExW(flags: u32, name: ?*const anyopaque, out: *?HMODULE) callconv(.winapi) BOOL;
pub extern "kernel32" fn GetModuleFileNameW(m: ?HMODULE, buf: [*]u16, n: u32) callconv(.winapi) u32;
pub extern "kernel32" fn SetProcessWorkingSetSize(p: HANDLE, min: usize, max: usize) callconv(.winapi) BOOL;
pub extern "kernel32" fn GetVolumePathNameW(path: [*:0]const u16, out: [*]u16, n: u32) callconv(.winapi) BOOL;
pub extern "kernel32" fn GetVolumeNameForVolumeMountPointW(mount: [*:0]const u16, out: [*]u16, n: u32) callconv(.winapi) BOOL;
pub extern "kernel32" fn GetDriveTypeW(root: [*:0]const u16) callconv(.winapi) u32;
pub extern "kernel32" fn GetLogicalDrives() callconv(.winapi) u32;
pub extern "kernel32" fn GetDiskFreeSpaceExW(root: [*:0]const u16, avail: ?*u64, total: ?*u64, free: ?*u64) callconv(.winapi) BOOL;
pub extern "kernel32" fn GetVolumeInformationW(root: [*:0]const u16, name: ?[*]u16, name_len: u32, serial: ?*u32, max_comp: ?*u32, flags: ?*u32, fs_name: ?[*]u16, fs_len: u32) callconv(.winapi) BOOL;
pub extern "kernel32" fn SetErrorMode(mode: u32) callconv(.winapi) u32;
pub extern "kernel32" fn GetFullPathNameW(name: [*:0]const u16, len: u32, buf: [*]u16, file: ?*?[*:0]u16) callconv(.winapi) u32;
pub extern "kernel32" fn CompareStringEx(locale: ?[*:0]const u16, flags: u32, a: [*]const u16, na: i32, b: [*]const u16, nb: i32, ver: ?*anyopaque, reserved: ?*anyopaque, lp: LPARAM) callconv(.winapi) i32;
pub extern "kernel32" fn ExpandEnvironmentStringsW(src: [*:0]const u16, dst: ?[*]u16, n: u32) callconv(.winapi) u32;

// advapi32
pub extern "advapi32" fn OpenProcessToken(p: HANDLE, access: u32, token: *?HANDLE) callconv(.winapi) BOOL;
pub extern "advapi32" fn GetTokenInformation(token: HANDLE, class: u32, info: ?*anyopaque, len: u32, ret: *u32) callconv(.winapi) BOOL;
pub extern "advapi32" fn ConvertSidToStringSidW(sid: *anyopaque, out: *?[*:0]u16) callconv(.winapi) BOOL;

// dwmapi
pub extern "dwmapi" fn DwmSetWindowAttribute(hwnd: HWND, attr: u32, value: *const anyopaque, size: u32) callconv(.winapi) HRESULT;
pub const DWMWA_CLOAK: u32 = 13;

/// A COM-allocated wide string as UTF-8 (WTF-8) in `gpa`; frees the COM string.
pub fn takeCoString(gpa: std.mem.Allocator, p: ?[*:0]u16) ?[]u8 {
    const s = p orelse return null;
    defer CoTaskMemFree(s);
    return std.unicode.wtf16LeToWtf8Alloc(gpa, std.mem.span(s)) catch null;
}

/// The NUL-terminated prefix of `buf` as UTF-8 (WTF-8) in `gpa`.
pub fn fromWide(gpa: std.mem.Allocator, buf: []const u16) ![]u8 {
    const n = std.mem.indexOfScalar(u16, buf, 0) orelse buf.len;
    return std.unicode.wtf16LeToWtf8Alloc(gpa, buf[0..n]);
}

/// `s` as a NUL-terminated UTF-16 (WTF-16) string in `gpa`, `/` made `\`.
pub fn widePath(gpa: std.mem.Allocator, s: []const u8) ![:0]u16 {
    const out = try std.unicode.wtf8ToWtf16LeAllocZ(gpa, s);
    for (out) |*c| if (c.* == '/') {
        c.* = '\\';
    };
    return out;
}

test "struct sizes match the 64-bit SDK" {
    if (@sizeOf(usize) != 8) return error.SkipZigTest;
    try std.testing.expectEqual(@as(usize, 112), @sizeOf(SHELLEXECUTEINFOW));
    try std.testing.expectEqual(@as(usize, 80), @sizeOf(MENUITEMINFOW));
    try std.testing.expectEqual(@as(usize, 104), @sizeOf(CMINVOKECOMMANDINFOEX));
    try std.testing.expectEqual(@as(usize, 696), @sizeOf(SHFILEINFOW));
    try std.testing.expectEqual(@as(usize, 24), @sizeOf(VARIANT));
    try std.testing.expectEqual(@as(usize, 92), @sizeOf(LOGFONTW));
    try std.testing.expectEqual(@as(usize, 32), @sizeOf(FORMATETC));
}
