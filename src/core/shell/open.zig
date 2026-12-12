//! Opening and launching (VeloFiles' open.rs): default app, "Open with",
//! terminal, VS Code, shortcuts, run as administrator, wallpaper, reveal,
//! Properties, and the folder picker. Errors keep Rust's wording.
const std = @import("std");
const builtin = @import("builtin");
const types = @import("types.zig");
const integration = @import("shell_integration.zig");
const fs = @import("../fs/fs.zig");
const com = @import("../../platform/win32/com.zig");
const api = @import("../../platform/win32/shell_api.zig");
const ids = @import("../../platform/win32/shell_guids.zig");
const sta = @import("../../platform/win32/sta.zig");
const w32 = @import("../../platform/win32/win32.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const is_windows = builtin.os.tag == .windows;
const R = types.Result(void);
const gpa = std.heap.page_allocator;

/// Starts a program without waiting; a detached thread reaps it.
pub fn launch(io: Io, argv: []const []const u8, cwd: ?[]const u8, no_window: bool) !void {
    const child = try gpa.create(std.process.Child);
    errdefer gpa.destroy(child);
    child.* = try std.process.spawn(io, .{
        .argv = argv,
        .cwd = if (cwd) |d| .{ .path = d } else .inherit,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .create_no_window = no_window,
    });
    const Reaper = struct {
        fn run(c: *std.process.Child, io2: Io) void {
            _ = c.wait(io2) catch {};
            gpa.destroy(c);
        }
    };
    const t = std.Thread.spawn(.{}, Reaper.run, .{ child, io }) catch {
        // Unreaped is better than killed: the program keeps running.
        return;
    };
    t.detach();
}

fn failed(a: Allocator, comptime fmt: []const u8, args: anytype, err: anyerror) !R {
    return .{ .err = try a.print(fmt ++ ": {s}", args ++ .{@errorName(err)}) };
}

fn backslashed(a: Allocator, path: []const u8) ![]u8 {
    const out = try a.dupe(u8, path);
    if (is_windows) std.mem.replaceScalar(u8, out, '/', '\\');
    return out;
}

/// Opens a file, folder or URL with its default app.
pub fn openExternal(a: Allocator, io: Io, path: []const u8) !R {
    const argv: []const []const u8 = switch (builtin.os.tag) {
        .windows => &.{ "cmd", "/C", "start", "", path },
        .macos => &.{ "open", path },
        else => &.{ "xdg-open", path },
    };
    launch(io, argv, null, true) catch |err| return failed(a, "Could not open “{s}”", .{path}, err);
    return .ok;
}

/// The "Open with" dialog (default app elsewhere).
pub fn openWithDialog(a: Allocator, io: Io, path: []const u8) !R {
    if (!is_windows) return openExternal(a, io, path);
    launch(io, &.{ "rundll32.exe", "shell32.dll,OpenAs_RunDLL", path }, null, true) catch |err|
        return failed(a, "Could not open “Open with” dialog for “{s}”", .{path}, err);
    return .ok;
}

/// `path` when a folder, else its parent when that is one.
pub fn resolveTargetDir(io: Io, path: []const u8) ?[]const u8 {
    if (fs.isDir(io, path)) return path;
    const parent = std.fs.path.dirname(path) orelse return null;
    return if (fs.isDir(io, parent)) parent else null;
}

/// A terminal in the folder (Windows Terminal, pwsh, powershell, cmd).
pub fn openInTerminal(a: Allocator, io: Io, path: []const u8) !R {
    const dir = resolveTargetDir(io, path) orelse return .{ .err = try a.print("Folder “{s}” does not exist.", .{path}) };
    switch (builtin.os.tag) {
        .windows => {
            if (launch(io, &.{ "wt.exe", "-d", dir }, null, false)) return .ok else |_| {}
            if (launch(io, &.{ "pwsh.exe", "-NoExit" }, dir, false)) return .ok else |_| {}
            if (launch(io, &.{ "powershell.exe", "-NoExit" }, dir, false)) return .ok else |_| {}
            launch(io, &.{ "cmd.exe", "/K" }, dir, false) catch |err| return failed(a, "Could not open terminal in “{s}”", .{dir}, err);
            return .ok;
        },
        .macos => {
            launch(io, &.{ "open", "-a", "Terminal", dir }, null, false) catch |err| return failed(a, "Could not open Terminal in “{s}”", .{dir}, err);
            return .ok;
        },
        else => {
            for ([_][]const u8{ "x-terminal-emulator", "kitty", "wezterm", "gnome-terminal", "konsole" }) |term| {
                if (launch(io, &.{term}, dir, false)) return .ok else |_| {}
            }
            return .{ .err = try a.print("No terminal emulator found for “{s}”.", .{dir}) };
        },
    }
}

fn findVsCode(a: Allocator, io: Io) ?[]const u8 {
    const bases = [_][2][]const u8{
        .{ "LOCALAPPDATA", "Programs\\Microsoft VS Code\\Code.exe" },
        .{ "ProgramFiles", "Microsoft VS Code\\Code.exe" },
        .{ "ProgramFiles(x86)", "Microsoft VS Code\\Code.exe" },
    };
    for (bases) |b| {
        const root = fs.getEnv(a, b[0]) orelse continue;
        const p = std.fs.path.join(a, &.{ root, b[1] }) catch continue;
        const st = Io.Dir.cwd().statFile(io, p, .{}) catch continue;
        if (st.kind == .file) return p;
    }
    return null;
}

/// Opens a file or folder in VS Code.
pub fn openInVsCode(a: Allocator, io: Io, path: []const u8) !R {
    if (!fs.exists(io, path)) return .{ .err = try a.print("“{s}” does not exist.", .{path}) };
    switch (builtin.os.tag) {
        .windows => {
            if (findVsCode(a, io)) |exe| {
                launch(io, &.{ exe, path }, null, false) catch |err| return failed(a, "Could not launch VS Code", .{}, err);
                return .ok;
            }
            launch(io, &.{ "cmd", "/C", "code", path }, null, true) catch |err|
                return failed(a, "Could not launch VS Code (is `code` installed?)", .{}, err);
        },
        .macos => {
            if (launch(io, &.{ "code", path }, null, false)) return .ok else |_| {}
            launch(io, &.{ "open", "-a", "Visual Studio Code", path }, null, false) catch |err| return failed(a, "Could not launch VS Code", .{}, err);
        },
        else => launch(io, &.{ "code", path }, null, false) catch |err| return failed(a, "Could not launch VS Code", .{}, err),
    }
    return .ok;
}

/// A symlink's target, or a .lnk's (ShellLink on the shell thread, 3 s).
pub fn resolveShortcutTarget(a: Allocator, io: Io, path: []const u8) !?[]const u8 {
    var buf: [4096]u8 = undefined;
    if (Io.Dir.cwd().readLink(io, path, &buf)) |n| {
        const target = buf[0..n];
        const resolved = if (std.fs.path.isAbsolute(target) or std.fs.path.dirname(path) == null)
            try a.dupe(u8, target)
        else
            try std.fs.path.join(a, &.{ std.fs.path.dirname(path).?, target });
        const cleaned = if (std.mem.startsWith(u8, resolved, "\\\\?\\")) resolved[4..] else resolved;
        if (cleaned.len > 0) return cleaned;
    } else |_| {}
    if (!is_windows) return null;
    if (!std.ascii.eqlIgnoreCase(std.fs.path.extension(path), ".lnk")) return null;
    const C = sta.Call(?[]const u8, struct { []const u8 });
    const c = try C.create(linkTarget);
    defer c.release();
    if (!c.start(.{try backslashed(c.arena(), path)})) return null;
    const out = (c.wait(3000) orelse return null).* orelse return null;
    return try a.dupe(u8, out);
}

fn linkTarget(arena: Allocator, _: ?w32.HWND, args: struct { []const u8 }) ?[]const u8 {
    var link: ?com.Object = null;
    if (com.failed(api.CoCreateInstance(&ids.CLSID_ShellLink, null, api.CLSCTX_INPROC_SERVER, &ids.IID_IShellLinkW, &link)) or link == null) return null;
    defer com.release(link);
    const persist = com.query(link.?, &ids.IID_IPersistFile) orelse return null;
    defer com.release(persist);
    const w = api.widePath(arena, args[0]) catch return null;
    if (com.failed(com.call(persist, ids.slot.pf_load, .{ w.ptr, api.STGM_READ }))) return null;
    var buf: [1024]u16 = @splat(0);
    if (com.failed(com.call(link.?, ids.slot.sl_get_path, .{ @as([*]u16, &buf), @as(i32, buf.len), @as(?*anyopaque, null), @as(u32, 0) }))) return null;
    const end = std.mem.indexOfScalar(u16, &buf, 0) orelse buf.len;
    const s = api.fromWide(arena, buf[0..end]) catch return null;
    const t = std.mem.trim(u8, s, " \t\r\n");
    return if (t.len == 0) null else t;
}

/// Runs a program elevated (the "runas" verb).
pub fn runAsAdministrator(a: Allocator, io: Io, path: []const u8) !R {
    if (!fs.exists(io, path)) return .{ .err = try a.print("“{s}” does not exist.", .{path}) };
    if (!is_windows) return .{ .err = "Run as administrator is only supported on Windows." };
    const norm = try backslashed(a, path);
    const verb = try api.widePath(a, "runas");
    const file = try api.widePath(a, norm);
    const dir = if (std.fs.path.dirnameWindows(norm)) |d| try api.widePath(a, d) else null;
    var sei: api.SHELLEXECUTEINFOW = .{ .lpVerb = verb.ptr, .lpFile = file.ptr, .lpDirectory = if (dir) |d| d.ptr else null };
    if (api.ShellExecuteExW(&sei) == 0)
        return .{ .err = try a.print("Could not run “{s}” as administrator: error {d}", .{ path, api.GetLastError() }) };
    return .ok;
}

/// Sets the desktop background (SPI_SETDESKWALLPAPER, saved and broadcast).
pub fn setDesktopWallpaper(a: Allocator, io: Io, path: []const u8) !R {
    const st = Io.Dir.cwd().statFile(io, path, .{}) catch null;
    if (st == null or st.?.kind != .file) return .{ .err = try a.print("Image “{s}” does not exist.", .{path}) };
    if (!is_windows) return .{ .err = "Setting desktop background is only supported on Windows." };
    const SPI_SETDESKWALLPAPER: u32 = 0x0014;
    const SPIF_UPDATEINIFILE_SENDCHANGE: u32 = 0x1 | 0x2;
    const w = try api.widePath(a, try backslashed(a, path));
    if (api.SystemParametersInfoW(SPI_SETDESKWALLPAPER, 0, @ptrCast(w.ptr), SPIF_UPDATEINIFILE_SENDCHANGE) == 0)
        return .{ .err = try a.print("Could not set desktop background: error {d}", .{api.GetLastError()}) };
    return .ok;
}

/// Shows the item selected in File Explorer (Finder; the folder elsewhere).
pub fn revealInFileExplorer(a: Allocator, io: Io, path: []const u8) !R {
    if (!fs.exists(io, path)) return .{ .err = try a.print("“{s}” does not exist.", .{path}) };
    switch (builtin.os.tag) {
        .windows => {
            const norm = try backslashed(a, path);
            const select = try a.print("/select,{s}", .{norm});
            // When we are the folder handler, SHOpenFolderAndSelectItems would open us.
            if (!integration.isDefaultFolderHandler(a, io)) {
                const C = sta.Call(bool, struct { []const u8 });
                const c = try C.create(openAndSelect);
                defer c.release();
                if (c.start(.{try c.arena().dupe(u8, norm)})) {
                    if (c.wait(3000)) |ok| if (ok.*) return .ok;
                }
            }
            launch(io, &.{ "explorer.exe", select }, null, false) catch |err|
                return failed(a, "Could not reveal “{s}” in File Explorer", .{path}, err);
            return .ok;
        },
        .macos => {
            launch(io, &.{ "open", "-R", path }, null, false) catch |err| return failed(a, "Could not reveal “{s}” in Finder", .{path}, err);
            return .ok;
        },
        else => {
            const dir = resolveTargetDir(io, path) orelse return .{ .err = try a.print("Folder “{s}” does not exist.", .{path}) };
            return openExternal(a, io, dir);
        },
    }
}

fn openAndSelect(arena: Allocator, _: ?w32.HWND, args: struct { []const u8 }) bool {
    const w = api.widePath(arena, args[0]) catch return false;
    const pidl = api.ILCreateFromPathW(w.ptr) orelse return false;
    defer api.ILFree(pidl);
    return !com.failed(api.SHOpenFolderAndSelectItems(pidl, 0, null, 0));
}

const PropsTask = struct {
    task: sta.Task = .{ .run = run },
    path: [:0]u16,

    fn run(t: *sta.Task, owner: ?w32.HWND) void {
        const p: *PropsTask = @fieldParentPtr("task", t);
        defer {
            gpa.free(p.path);
            gpa.destroy(p);
        }
        const verb = std.unicode.utf8ToUtf16LeStringLiteral("properties");
        var sei: api.SHELLEXECUTEINFOW = .{ .fMask = api.SEE_MASK_INVOKEIDLIST, .hwnd = owner, .lpVerb = verb, .lpFile = p.path.ptr };
        _ = api.ShellExecuteExW(&sei);
    }
};

/// The shell's Properties sheet (owned by the shell thread's window);
/// reveals the item elsewhere.
pub fn showSystemProperties(a: Allocator, io: Io, path: []const u8) !R {
    if (!fs.exists(io, path)) return .{ .err = try a.print("“{s}” does not exist.", .{path}) };
    if (!is_windows) return revealInFileExplorer(a, io, path);
    const t = try gpa.create(PropsTask);
    t.* = .{ .path = api.widePath(gpa, path) catch |err| {
        gpa.destroy(t);
        return err;
    } };
    if (!sta.post(&t.task)) {
        gpa.free(t.path);
        gpa.destroy(t);
    }
    return .ok;
}

/// The nearest existing folder at or above `initial_dir` (trimmed).
pub fn resolveExistingInitialDir(io: Io, initial_dir: []const u8) ?[]const u8 {
    var cur = std.mem.trim(u8, initial_dir, " \t\r\n");
    if (cur.len == 0) return null;
    while (true) {
        if (fs.isDir(io, cur)) return cur;
        const parent = std.fs.path.dirname(cur) orelse return null;
        if (parent.len == 0 or std.mem.eql(u8, parent, cur)) return null;
        cur = parent;
    }
}

/// The folder picker (IFileOpenDialog on its own STA thread); null when
/// cancelled, and always off Windows.
pub fn pickFolder(a: Allocator, io: Io, initial_dir: []const u8, title: []const u8) !types.Result(?[]const u8) {
    if (!is_windows) return .{ .ok = null };
    const Ctx = struct { a: Allocator, start: ?[]const u8, title: []const u8, out: types.Result(?[]const u8) = .{ .ok = null } };
    var ctx: Ctx = .{ .a = a, .start = resolveExistingInitialDir(io, initial_dir), .title = std.mem.trim(u8, title, " \t\r\n") };
    const Worker = struct {
        fn run(c: *Ctx) void {
            c.out = pickOnThread(c.a, c.start, c.title) catch .{ .err = "Out of memory." };
        }
    };
    const t = std.Thread.spawn(.{}, Worker.run, .{&ctx}) catch |err|
        return .{ .err = try a.print("Could not spawn folder picker thread: {s}", .{@errorName(err)}) };
    t.join();
    return ctx.out;
}

fn hex(hr: com.HRESULT) u32 {
    return @bitCast(hr);
}

fn pickOnThread(a: Allocator, start: ?[]const u8, title: []const u8) !types.Result(?[]const u8) {
    const FOS_NOCHANGEDIR: u32 = 0x8;
    const FOS_PICKFOLDERS: u32 = 0x20;
    const FOS_FORCEFILESYSTEM: u32 = 0x40;
    const FOS_PATHMUSTEXIST: u32 = 0x800;
    const hr_init = com.CoInitializeEx(null, api.COINIT_APARTMENTTHREADED | api.COINIT_DISABLE_OLE1DDE);
    defer if (!com.failed(hr_init)) api.CoUninitialize();
    var dlg_raw: ?com.Object = null;
    var hr = api.CoCreateInstance(&ids.CLSID_FileOpenDialog, null, api.CLSCTX_INPROC_SERVER, &ids.IID_IFileOpenDialog, &dlg_raw);
    if (com.failed(hr) or dlg_raw == null) return .{ .err = try a.print("Could not open folder picker: 0x{X:0>8}", .{hex(hr)}) };
    const dlg = dlg_raw.?;
    defer com.release(dlg);
    var opts: u32 = 0;
    hr = com.call(dlg, ids.slot.fd_get_options, .{&opts});
    if (com.failed(hr)) return .{ .err = try a.print("Could not read folder picker options: 0x{X:0>8}", .{hex(hr)}) };
    hr = com.call(dlg, ids.slot.fd_set_options, .{opts | FOS_PICKFOLDERS | FOS_FORCEFILESYSTEM | FOS_PATHMUSTEXIST | FOS_NOCHANGEDIR});
    if (com.failed(hr)) return .{ .err = try a.print("Could not configure folder picker: 0x{X:0>8}", .{hex(hr)}) };
    if (title.len > 0) {
        const wt = try api.widePath(a, title);
        _ = com.call(dlg, ids.slot.fd_set_title, .{wt.ptr});
    }
    if (start) |dir| {
        const wd = try api.widePath(a, dir);
        var item: ?com.Object = null;
        if (!com.failed(api.SHCreateItemFromParsingName(wd.ptr, null, &ids.IID_IShellItem, &item)) and item != null) {
            _ = com.call(dlg, ids.slot.fd_set_folder, .{item.?});
            com.release(item);
        }
    }
    hr = com.call(dlg, ids.slot.fd_show, .{w32.GetForegroundWindow()});
    if (hr == api.HRESULT_CANCELLED) return .{ .ok = null };
    if (com.failed(hr)) return .{ .err = try a.print("Folder picker failed: 0x{X:0>8}", .{hex(hr)}) };
    var result: ?com.Object = null;
    hr = com.call(dlg, ids.slot.fd_get_result, .{&result});
    if (com.failed(hr) or result == null) return .{ .err = try a.print("Could not read selected folder: 0x{X:0>8}", .{hex(hr)}) };
    defer com.release(result);
    var name: ?[*:0]u16 = null;
    hr = com.call(result.?, ids.slot.si_get_display_name, .{ api.SIGDN_FILESYSPATH, &name });
    if (com.failed(hr)) return .{ .err = try a.print("Could not resolve selected path: 0x{X:0>8}", .{hex(hr)}) };
    const s = api.takeCoString(a, name) orelse return .{ .ok = null };
    return .{ .ok = if (s.len == 0) null else s };
}

test "target folders and initial folders resolve upwards" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const file = try std.fs.path.join(a, &.{ root, "f.txt" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = file, .data = "x" });
    try std.testing.expectEqualStrings(root, resolveTargetDir(io, root).?);
    try std.testing.expectEqualStrings(root, resolveTargetDir(io, file).?);
    try std.testing.expect(resolveTargetDir(io, "/no/such/dir/x") == null);
    const deep = try std.fs.path.join(a, &.{ root, "a", "b", "c" });
    try std.testing.expectEqualStrings(root, resolveExistingInitialDir(io, deep).?);
    try std.testing.expect(resolveExistingInitialDir(io, "   ") == null);
    try std.testing.expect((try resolveShortcutTarget(a, io, file)) == null);
    try std.testing.expectEqualStrings("“/no/such” does not exist.", (try openInVsCode(a, io, "/no/such")).err);
    try std.testing.expectEqualStrings("Image “/no/such” does not exist.", (try setDesktopWallpaper(a, io, "/no/such")).err);
    if (!is_windows) {
        try std.testing.expect((try runAsAdministrator(a, io, file)).err.len > 0);
        try std.testing.expect((try pickFolder(a, io, root, "t")).ok == null);
    }
}

test "symlinks resolve to their target" {
    if (is_windows) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.symLink(io, "target.txt", "link", .{});
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const link = try std.fs.path.join(a, &.{ root, "link" });
    const got = (try resolveShortcutTarget(a, io, link)).?;
    try std.testing.expectEqualStrings(try std.fs.path.join(a, &.{ root, "target.txt" }), got);
}
