//! What Settings changes outside the prefs store (VeloFiles prefs.ts
//! effects): the display language, the font family of the theme, the
//! installed fonts, launch at login, the default folder handler and Win+E,
//! Windows Quick Access sync, the git CLI (through `GitHooks`), the logs
//! folder and the version text. Shell work runs on core/jobs workers; the
//! answers land here on the main thread and redraw.
const std = @import("std");
const builtin = @import("builtin");
const myzig = @import("myzig");
const app = @import("../app/app.zig");
const shell = @import("../core/shell/shell.zig");
const jobs = @import("../core/jobs.zig");
const L = @import("../i18n/i18n.zig").L;
const Explorer = @import("explorer.zig").Explorer;
const SettingsView = @import("../ui/settings/state.zig").State;
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const app_id = "io.github.hunghg255.myexplorer";
/// The family of the bundled font (assets/fonts).
pub const bundled_family = "Noto Sans SC";

/// The git CLI as glue/git_state.zig knows it, reached through hooks so
/// Settings does not depend on how git is wired.
pub const GitInfo = struct { available: ?bool = null, version: []const u8 = "", path: []const u8 = "" };
pub const GitHooks = struct {
    ctx: ?*anyopaque = null,
    info: ?*const fn (ctx: ?*anyopaque) GitInfo = null,
    /// Probe again with this custom path ("" = from PATH).
    reprobe: ?*const fn (ctx: ?*anyopaque, custom_path: []const u8) void = null,
    clear_cache: ?*const fn (ctx: ?*anyopaque) void = null,
};

pub const QuickAccessSync = union(enum) { none, syncing, added: usize, failed: []const u8 };

pub const Options = struct {
    /// Arguments written to the login item (`"<exe>" <args>`).
    login_args: []const u8 = "--background",
    git: GitHooks = .{},
    /// Ask the shell at start (tests: false).
    probe: bool = true,
};

pub const Settings = struct {
    gpa: Allocator,
    ex: *Explorer,
    view: SettingsView = .{},
    login_args: []const u8,
    git: GitHooks,
    fonts_arena: std.heap.ArenaAllocator,
    fonts: []const []const u8 = &.{},
    fonts_loading: bool = false,
    fonts_loaded: bool = false,
    integration: shell.ShellIntegrationStatus = .{},
    integration_path: std.ArrayList(u8) = .empty,
    integration_busy: bool = false,
    quick_access: QuickAccessSync = .none,
    qa_error: std.ArrayList(u8) = .empty,
    last_error: std.ArrayList(u8) = .empty,
    language_seen: ?app.prefs.Language = null,
    /// Jobs still running (they point here): `deinit` waits for none.
    running: u32 = 0,
    version: u32 = 0,

    pub fn init(s: *Settings, ex: *Explorer, o: Options) void {
        s.* = .{ .gpa = ex.gpa, .ex = ex, .login_args = o.login_args, .git = o.git, .fonts_arena = .init(ex.gpa) };
        if (o.probe) {
            s.refreshIntegration();
            s.refreshLaunchAtLogin();
        }
    }

    pub fn deinit(s: *Settings) void {
        s.fonts_arena.deinit();
        s.integration_path.deinit(s.gpa);
        s.qa_error.deinit(s.gpa);
        s.last_error.deinit(s.gpa);
    }

    fn changed(s: *Settings) void {
        s.version +%= 1;
        s.ex.redraw();
    }

    /// Applies what the prefs changed that the view does not apply itself
    /// (the language). Cheap: call it each frame or tick.
    pub fn sync(s: *Settings) void {
        const lang = s.ex.prefs.language;
        if (s.language_seen == lang) return;
        s.language_seen = lang;
        applyLanguage(s.gpa, lang);
        s.ex.redraw();
    }

    /// Opens Settings at `section` in the next frame (from the update pill,
    /// the tray, release notes).
    pub fn request(s: *Settings, section: @import("../ui/settings/state.zig").Section) void {
        s.view.requested = section;
        s.changed();
    }

    // Fonts -------------------------------------------------------------------

    /// Lists the installed font families on a worker (`force`: again).
    pub fn loadFonts(s: *Settings, force: bool) void {
        if (s.fonts_loading or (s.fonts_loaded and !force)) return;
        s.fonts_loading = true;
        spawn(s, []const []const u8, workFonts, {}, applyFonts);
        s.changed();
    }

    fn workFonts(a: Allocator, io: Io, _: void) []const []const u8 {
        return shell.systemFonts(a, io) catch &.{};
    }

    fn applyFonts(s: *Settings, list: []const []const u8) void {
        s.fonts_loading = false;
        s.fonts_loaded = true;
        _ = s.fonts_arena.reset(.retain_capacity);
        const a = s.fonts_arena.allocator();
        const out = a.alloc([]const u8, list.len) catch return;
        for (list, out) |f, *o| o.* = a.dupe(u8, f) catch "";
        s.fonts = out;
        s.changed();
    }

    // Launch at login -------------------------------------------------------------

    pub fn refreshLaunchAtLogin(s: *Settings) void {
        spawn(s, bool, workLoginGet, {}, applyLogin);
    }

    fn workLoginGet(a: Allocator, io: Io, _: void) bool {
        return shell.launchAtLogin(a, io);
    }

    fn applyLogin(s: *Settings, on: bool) void {
        s.ex.prefs.launch_at_login = on;
        s.ex.prefs.launch_at_login_busy = false;
        s.ex.prefs.version +%= 1;
        s.changed();
    }

    pub fn setLaunchAtLogin(s: *Settings, on: bool) void {
        if (s.ex.prefs.launch_at_login_busy) return;
        s.ex.prefs.launch_at_login_busy = true;
        spawn(s, BoolResult, workLoginSet, LoginSet{ .on = on, .args = s.login_args }, applyBoolResult(applyLoginSet));
        s.changed();
    }

    const LoginSet = struct { on: bool, args: []const u8 };
    fn workLoginSet(a: Allocator, io: Io, x: LoginSet) BoolResult {
        const r = shell.setLaunchAtLogin(a, io, x.on, x.args) catch |e| return .{ .err = @errorName(e) };
        return toBool(a, r);
    }

    fn applyLoginSet(s: *Settings, r: ?bool) void {
        s.ex.prefs.launch_at_login_busy = false;
        if (r) |on| s.ex.prefs.launch_at_login = on;
        s.ex.prefs.version +%= 1;
    }

    // Default folder handler, Win+E ------------------------------------------------

    pub fn refreshIntegration(s: *Settings) void {
        spawn(s, shell.ShellIntegrationStatus, workIntegration, {}, applyIntegration);
    }

    fn workIntegration(a: Allocator, io: Io, _: void) shell.ShellIntegrationStatus {
        return shell.shellIntegrationStatus(a, io);
    }

    fn applyIntegration(s: *Settings, st: shell.ShellIntegrationStatus) void {
        s.integration_path.clearRetainingCapacity();
        s.integration_path.appendSlice(s.gpa, st.exe_path) catch {};
        s.integration = st;
        s.integration.exe_path = s.integration_path.items;
        s.integration_busy = false;
        s.changed();
    }

    pub fn setDefaultFolderHandler(s: *Settings, on: bool) void {
        if (s.integration_busy) return;
        s.integration_busy = true;
        spawn(s, BoolResult, workFolderHandler, on, applyBoolResult(afterIntegration));
        s.changed();
    }

    pub fn setWinEHandler(s: *Settings, on: bool) void {
        if (s.integration_busy) return;
        s.integration_busy = true;
        spawn(s, BoolResult, workWinE, on, applyBoolResult(afterIntegration));
        s.changed();
    }

    fn workFolderHandler(a: Allocator, io: Io, on: bool) BoolResult {
        const r = shell.setDefaultFolderHandler(a, io, on) catch |e| return .{ .err = @errorName(e) };
        return toBool(a, r);
    }

    fn workWinE(a: Allocator, io: Io, on: bool) BoolResult {
        const r = shell.setWinEHandler(a, io, on) catch |e| return .{ .err = @errorName(e) };
        return toBool(a, r);
    }

    fn afterIntegration(s: *Settings, _: ?bool) void {
        s.integration_busy = false;
        s.refreshIntegration();
    }

    // Windows Quick Access ------------------------------------------------------

    pub fn syncQuickAccess(s: *Settings) void {
        if (s.quick_access == .syncing) return;
        s.quick_access = .syncing;
        spawn(s, QaResult, workQuickAccess, {}, applyQuickAccess);
        s.changed();
    }

    const QaResult = union(enum) { ok: []const app.prefs.Favorite, err: []const u8 };

    fn workQuickAccess(a: Allocator, io: Io, _: void) QaResult {
        const r = shell.windowsQuickAccess(a, io) catch |e| return .{ .err = @errorName(e) };
        return switch (r) {
            .err => |m| .{ .err = m },
            .ok => |list| blk: {
                const out = a.alloc(app.prefs.Favorite, list.len) catch return .{ .err = "OutOfMemory" };
                for (list, out) |f, *o| o.* = .{ .path = f.path, .label = f.label };
                break :blk .{ .ok = out };
            },
        };
    }

    fn applyQuickAccess(s: *Settings, r: QaResult) void {
        switch (r) {
            .ok => |items| {
                const n = s.ex.prefs.importQuickAccess(items, s.ex.backend.quickAccess()) catch 0;
                s.quick_access = .{ .added = n };
            },
            .err => |m| {
                s.qa_error.clearRetainingCapacity();
                s.qa_error.appendSlice(s.gpa, m) catch {};
                s.quick_access = .{ .failed = s.qa_error.items };
            },
        }
        s.changed();
    }

    // Git -------------------------------------------------------------------------

    pub fn gitInfo(s: *const Settings) GitInfo {
        const f = s.git.info orelse return .{};
        return f(s.git.ctx);
    }

    /// Saves the custom path ("" = auto) and probes git again.
    pub fn applyGitPath(s: *Settings, path: []const u8) void {
        s.ex.prefs.setGitExecutablePath(path) catch return;
        s.redetectGit();
    }

    pub fn redetectGit(s: *Settings) void {
        if (s.git.reprobe) |f| f(s.git.ctx, s.ex.prefs.git_executable_path);
        s.changed();
    }

    pub fn clearGitCache(s: *Settings) void {
        if (s.git.clear_cache) |f| f(s.git.ctx);
        s.changed();
    }

    // About -------------------------------------------------------------------------

    /// Opens the folder of the app's log files.
    pub fn openLogsFolder(s: *Settings) void {
        var arena: std.heap.ArenaAllocator = .init(s.gpa);
        defer arena.deinit();
        const dir = shell.logDirPath(arena.allocator(), s.ex.io) catch return;
        _ = s.ex.openPath(dir);
    }

    /// "MyExplorer 0.5.0 · dev.myexplorer.app · Windows · 8 cores", copied.
    pub fn copyVersionInfo(s: *Settings, version: []const u8, search_engine: []const u8) void {
        var buf: [512]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, "MyExplorer {s}\nApp ID: {s}\nPlatform: {s} {s}\nCPU: {d}\nSearch: {s}\nZig {s} · myzig", .{
            version, app_id, @tagName(builtin.target.os.tag), @tagName(builtin.target.cpu.arch), cpuCount(), search_engine, builtin.zig_version_string,
        }) catch return;
        s.ex.copyText(text);
    }
};

pub fn cpuCount() u32 {
    return @intCast(std.Thread.getCpuCount() catch 1);
}

/// The family the theme draws with: null = the system's.
pub fn fontFamily(p: *const app.prefs.Prefs) ?[]const u8 {
    if (std.mem.eql(u8, p.font_family, app.prefs.bundled_font)) return bundled_family;
    if (std.mem.eql(u8, p.font_family, "system")) return null;
    return p.font_family;
}

/// The catalog language for a preference ("system": the user's best match).
pub fn localeOf(gpa: Allocator, lang: app.prefs.Language) []const u8 {
    return switch (lang) {
        .en => "en",
        .@"zh-CN" => "zh",
        .system => blk: {
            if (builtin.is_test) break :blk "en";
            const langs = myzig.system.languages(gpa) catch break :blk "en";
            defer myzig.system.freeList(gpa, langs);
            const supported = L.common.languages;
            const best = myzig.i18n.matchedLanguage(@ptrCast(langs), supported);
            for (supported) |s| if (std.mem.eql(u8, s, best)) break :blk s;
            break :blk "en";
        },
    };
}

pub fn applyLanguage(gpa: Allocator, lang: app.prefs.Language) void {
    myzig.i18n.setLocale(localeOf(gpa, lang));
}

const BoolResult = union(enum) { ok: bool, err: []const u8 };

fn toBool(a: Allocator, r: shell.Result(bool)) BoolResult {
    return switch (r) {
        .ok => |v| .{ .ok = v },
        .err => |m| .{ .err = a.dupe(u8, m) catch "error" },
    };
}

/// Keeps the error text of a failed call, then hands `?bool` on.
fn applyBoolResult(comptime then: fn (*Settings, ?bool) void) fn (*Settings, BoolResult) void {
    return struct {
        fn f(s: *Settings, r: BoolResult) void {
            s.last_error.clearRetainingCapacity();
            switch (r) {
                .ok => |v| then(s, v),
                .err => |m| {
                    s.last_error.appendSlice(s.gpa, m) catch {};
                    then(s, null);
                },
            }
            s.changed();
        }
    }.f;
}

/// Runs `work(arena, io, arg)` on a worker; `apply(s, result)` on the
/// main thread, then the arena (and the result in it) goes.
fn spawn(s: *Settings, comptime T: type, comptime work: anytype, arg: anytype, comptime apply: fn (*Settings, T) void) void {
    const Arg = @TypeOf(arg);
    const J = struct {
        job: jobs.Job = .{ .run = runIt, .done = doneIt },
        s: *Settings,
        arena: std.heap.ArenaAllocator,
        arg: Arg,
        result: T = undefined,

        fn runIt(jb: *jobs.Job) void {
            const j: *@This() = @fieldParentPtr("job", jb);
            j.result = work(j.arena.allocator(), j.s.ex.io, j.arg);
        }

        fn doneIt(jb: *jobs.Job) void {
            const j: *@This() = @fieldParentPtr("job", jb);
            const st = j.s;
            st.running -= 1;
            apply(st, j.result);
            j.arena.deinit();
            st.gpa.destroy(j);
        }
    };
    const j = s.gpa.create(J) catch return;
    j.* = .{ .s = s, .arena = .init(s.gpa), .arg = arg };
    s.running += 1;
    jobs.submit(&j.job);
}

test {
    _ = @import("settings_glue_test.zig");
}
