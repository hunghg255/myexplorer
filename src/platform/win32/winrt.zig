//! The Windows Runtime without headers: HSTRINGs, activation factories,
//! instances of runtime classes (combase.dll, loaded on first use), and
//! waiting on IAsyncOperation/IAsyncAction by polling IAsyncInfo (no
//! completion delegate object needed). After myzig's src/windows/winrt.zig
//! (MIT). IIDs: Windows SDK 10.0.22621 `windows.foundation.h`.
const std = @import("std");
const builtin = @import("builtin");
const com = @import("com.zig");

pub const HSTRING = ?*opaque {};

extern "kernel32" fn LoadLibraryW(name: [*:0]const u16) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn GetProcAddress(module: *anyopaque, name: [*:0]const u8) callconv(.winapi) ?*const anyopaque;
extern "kernel32" fn Sleep(ms: u32) callconv(.winapi) void;

const Api = struct {
    WindowsCreateString: *const fn (s: [*]const u16, len: u32, out: *HSTRING) callconv(.winapi) com.HRESULT,
    WindowsDeleteString: *const fn (s: HSTRING) callconv(.winapi) com.HRESULT,
    RoGetActivationFactory: *const fn (class: HSTRING, iid: *const com.GUID, out: *?com.Object) callconv(.winapi) com.HRESULT,
    RoActivateInstance: *const fn (class: HSTRING, out: *?com.Object) callconv(.winapi) com.HRESULT,
};

var api: Api = undefined;
var state: std.atomic.Value(u8) = .init(0); // 0 untried, 1 ok, 2 missing

/// Loads combase.dll's functions; false before Windows 8 and off Windows.
pub fn load() bool {
    if (builtin.os.tag != .windows) return false;
    switch (state.load(.acquire)) {
        1 => return true,
        2 => return false,
        else => {},
    }
    const lib = LoadLibraryW(std.unicode.utf8ToUtf16LeStringLiteral("combase.dll")) orelse {
        state.store(2, .release);
        return false;
    };
    inline for (@typeInfo(Api).@"struct".field_names) |name| {
        @field(api, name) = @ptrCast(@alignCast(GetProcAddress(lib, name) orelse {
            state.store(2, .release);
            return false;
        }));
    }
    state.store(1, .release);
    return true;
}

/// An HSTRING of `s` (at most 8k UTF-16 units), which `free` deletes.
pub fn string(s: []const u8) !HSTRING {
    if (!load()) return error.Unsupported;
    if (s.len == 0) return null;
    var units: [8192]u16 = undefined;
    const n = std.unicode.utf8ToUtf16Le(&units, s) catch return error.InvalidUtf8;
    var out: HSTRING = null;
    if (com.failed(api.WindowsCreateString(&units, @intCast(n), &out))) return error.OutOfMemory;
    return out;
}

pub fn free(s: HSTRING) void {
    if (s != null and state.load(.acquire) == 1) _ = api.WindowsDeleteString(s);
}

/// The activation factory (or statics) of runtime class `class` as `iid`.
pub fn factory(class: []const u8, iid: *const com.GUID) !com.Object {
    const name = try string(class);
    defer free(name);
    var out: ?com.Object = null;
    if (com.failed(api.RoGetActivationFactory(name, iid, &out))) return error.ClassNotRegistered;
    return out orelse error.ClassNotRegistered;
}

/// A new instance of runtime class `class`, as `iid`.
pub fn activate(class: []const u8, iid: *const com.GUID) !com.Object {
    const name = try string(class);
    defer free(name);
    var out: ?com.Object = null;
    if (com.failed(api.RoActivateInstance(name, &out))) return error.ClassNotRegistered;
    const obj = out orelse return error.ClassNotRegistered;
    defer com.release(obj);
    return com.query(obj, iid) orelse error.NoInterface;
}

/// IInspectable's methods come after IUnknown's: an interface's own
/// methods start at this index.
pub const first_method = 6;

pub const iid_async_info = com.GUID.parse("00000036-0000-0000-c000-000000000046");
// IAsyncInfo: get_Id 6, get_Status 7, get_ErrorCode 8, Cancel 9, Close 10.
const async_info_status = first_method + 1;
const async_info_error = first_method + 2;
const async_info_cancel = first_method + 3;
// IAsyncOperation<T> and IAsyncAction: put_Completed 6, get_Completed 7, GetResults 8.
const async_get_results = first_method + 2;

/// Waits for `op` (an IAsyncOperation<T> or IAsyncAction) to finish, at
/// most `timeout_ms`, polling its IAsyncInfo.
pub fn wait(op: com.Object, timeout_ms: u32) !void {
    const info = com.query(op, &iid_async_info) orelse return error.NoInterface;
    defer com.release(info);
    var waited: u32 = 0;
    while (true) {
        var status: i32 = 0;
        if (com.failed(com.call(info, async_info_status, .{&status}))) return error.AsyncFailed;
        switch (status) {
            0 => {}, // started
            1 => return,
            2 => return error.Canceled,
            else => {
                var code: com.HRESULT = 0;
                _ = com.call(info, async_info_error, .{&code});
                return error.AsyncFailed;
            },
        }
        if (waited >= timeout_ms) {
            _ = com.call(info, async_info_cancel, .{});
            return error.Timeout;
        }
        Sleep(if (waited < 20) 1 else 5);
        waited += if (waited < 20) 1 else 5;
    }
}

/// The result object of a finished IAsyncOperation<T> (T an interface).
pub fn resultObject(op: com.Object) !com.Object {
    var out: ?com.Object = null;
    if (com.failed(com.call(op, async_get_results, .{&out}))) return error.AsyncFailed;
    return out orelse error.AsyncFailed;
}

/// Waits for an IAsyncAction and checks its outcome.
pub fn finishAction(op: com.Object, timeout_ms: u32) !void {
    try wait(op, timeout_ms);
    if (com.failed(com.call(op, async_get_results, .{}))) return error.AsyncFailed;
}

test "combase loads where there is a Windows Runtime" {
    if (builtin.os.tag != .windows) {
        try std.testing.expect(!load());
        return error.SkipZigTest;
    }
    if (!load()) return error.SkipZigTest;
    const s = try string("hello");
    defer free(s);
}
