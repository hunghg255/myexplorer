//! myexplorer: entry point. `myexplorer [path] [/select,path]`.
//!
//! Creates the app (one instance: later launches hand their target over),
//! the job workers, the Explorer model (glue) and its windows; the model
//! reaches the platform through hooks: redraws, the tick timer, native
//! windows, opening files and the clipboard.
const std = @import("std");
const builtin = @import("builtin");
const myzig = @import("myzig");
const mainthread = @import("mainthread");
const build_options = @import("build_options");
const jobs = @import("core/jobs.zig");
const glue = @import("glue/glue.zig");
const root_view = @import("ui/root.zig");
const icons_more = @import("ui/icons_more.zig");
const updater_net = @import("glue/updater_net.zig");

const app_name = "myexplorer";

/// A native window and its model.
const Slot = struct {
    main: *Main,
    model: *glue.Win,
    win: *myzig.Window,
};

const Main = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    app: *myzig.App,
    ex: *glue.Explorer = undefined,
    slots: std.ArrayList(*Slot) = .empty,
    material: myzig.Material = .none,
    /// The Explorer exists (set after create, cleared by `shutdown`).
    alive: bool = false,
    /// `--background` (launch at login): the first window starts hidden.
    start_hidden: bool = false,

    fn hooks(m: *Main) glue.Hooks {
        return .{
            .ctx = m,
            .redraw = redrawAll,
            .arm_timer = armTimer,
            .open_window = openWindow,
            .close_window = closeWindow,
            .open_path = openPath,
            .copy_text = copyText,
            .quit = quit,
            .pick_folder = pickFolder,
            .show_system_properties = systemProperties,
        };
    }

    fn pickFolder(ctx: ?*anyopaque, gpa: std.mem.Allocator, start: []const u8, title: []const u8) ?[]u8 {
        return glue.shell_actions.pickFolder(of(ctx).ex, gpa, start, title);
    }

    fn systemProperties(ctx: ?*anyopaque, path: []const u8) bool {
        return glue.shell_actions.systemProperties(of(ctx).ex, path);
    }

    /// Before the Explorer goes: closes the windows (their sessions are
    /// saved), stops the jobs and runs the results they posted, so that
    /// nothing touches the Explorer after it is destroyed and every job
    /// frees what it holds (also when `run` failed, as a failing
    /// `--myzig-script` step makes it).
    fn shutdown(m: *Main) void {
        while (m.slots.items.len > 0) m.slots.items[m.slots.items.len - 1].win.close();
        m.slots.deinit(m.gpa);
        m.slots = .empty;
        jobs.deinit();
        if (builtin.os.tag == .windows or builtin.os.tag == .linux or builtin.os.tag == .macos) {
            var flag: std.atomic.Value(bool) = .init(false);
            if (jobs.post(&flag, setFlag)) mainthread.runUntil(&flag);
        }
        m.alive = false;
    }

    fn setFlag(ctx: ?*anyopaque) callconv(.c) void {
        const f: *std.atomic.Value(bool) = @ptrCast(@alignCast(ctx.?));
        f.store(true, .release);
    }

    fn of(ctx: ?*anyopaque) *Main {
        return @ptrCast(@alignCast(ctx.?));
    }

    fn redrawAll(ctx: ?*anyopaque) void {
        const m = of(ctx);
        const mat = materialOf(m.ex);
        for (m.slots.items) |s| {
            if (mat != m.material) _ = s.win.setMaterial(mat);
            s.win.redraw();
        }
        m.material = mat;
    }

    fn armTimer(ctx: ?*anyopaque, ms: u64) void {
        myzig.App.after(ms, ctx, onTimer);
    }

    fn onTimer(ctx: ?*anyopaque) callconv(.c) void {
        of(ctx).ex.tick();
    }

    fn openPath(_: ?*anyopaque, path: []const u8) bool {
        return myzig.shell.openPath(path);
    }

    fn copyText(_: ?*anyopaque, text: []const u8) void {
        myzig.clipboard.writeText(text);
    }

    fn quit(ctx: ?*anyopaque) void {
        of(ctx).app.quit();
    }

    /// Opens the native window of registry window `id`.
    fn openWindow(ctx: ?*anyopaque, id: []const u8) void {
        const m = of(ctx);
        m.open(id) catch |e| std.log.err("cannot open a window: {s}", .{@errorName(e)});
    }

    fn open(m: *Main, id: []const u8) !void {
        const model = try m.ex.attachWindow(id);
        errdefer m.ex.closeWindow(model);
        const slot = try m.gpa.create(Slot);
        errdefer m.gpa.destroy(slot);
        slot.* = .{ .main = m, .model = model, .win = undefined };
        const primary = model.tabs.is_primary;
        slot.win = try m.app.newWindow(.{
            .title = app_name,
            .width = 1220,
            .height = 780,
            .min_width = 820,
            .min_height = 520,
            .title_bar = .hidden,
            .title_bar_height = 40,
            .state = if (primary) myzig.windowState("main") else null,
            .material = materialOf(m.ex),
            .on_close = .{ .ctx = slot, .func = onClose },
            .on_close_request = .of(slot, onCloseRequest),
            .on_event = .of(slot, onEvent),
            .on_drop = .of(slot, onDrop),
            .visible = !(m.start_hidden and primary),
            .content = .{ .view = .init(model, root_view.view) },
        });
        model.native = slot.win;
        try m.slots.append(m.gpa, slot);
        if (m.start_hidden and primary) {
            m.start_hidden = false;
            if (m.ex.services) |s| {
                s.hidden = true;
                s.search.setIdle(true);
            }
        }
    }

    fn onCloseRequest(slot: *Slot, _: *myzig.Window) bool {
        const s = slot.main.ex.services orelse return true;
        return s.closeRequest(slot.model);
    }

    /// Focus refreshes drives and the OS clipboard; the app in the
    /// background a while trims its memory.
    fn onEvent(slot: *Slot, _: *myzig.Window, e: myzig.WindowEvent) void {
        const m = slot.main;
        if (!m.alive) return;
        switch (e) {
            .focus => m.ex.onFocus(true),
            .blur => m.ex.onFocus(false),
            else => {},
        }
    }

    fn closeWindow(ctx: ?*anyopaque, w: *glue.Win) void {
        const m = of(ctx);
        for (m.slots.items) |s| if (s.model == w) return s.win.close();
        m.ex.closeWindow(w);
    }

    fn onClose(ctx: *anyopaque, _: *myzig.Window) void {
        const slot: *Slot = @ptrCast(@alignCast(ctx));
        const m = slot.main;
        for (m.slots.items, 0..) |s, i| if (s == slot) {
            _ = m.slots.orderedRemove(i);
            break;
        };
        if (m.alive) m.ex.closeWindow(slot.model);
        m.gpa.destroy(slot);
    }

    /// Files dropped from other apps: copied into the active pane's folder
    /// (our own drag coming back within 500 ms is ignored).
    fn onDrop(slot: *Slot, _: *myzig.Window, paths: []const []const u8) void {
        const w = slot.model;
        glue.shell_actions.importDropped(w, paths, w.tabs.currentPath(), false);
    }

    /// Another launch handed its command line over: its target opens in
    /// a new tab of the first window, which comes forward.
    fn onSecondInstance(m: *Main, si: myzig.SecondInstance) void {
        const target = glue.launch.parse(m.gpa, userArgs(si.args), si.working_dir) catch null;
        defer if (target) |t| m.gpa.free(t.path);
        if (m.slots.items.len == 0) {
            m.ex.openWindow(.{}) catch {};
            return;
        }
        const s = m.slots.items[0];
        if (target) |t| {
            const o = glue.launch.resolve(m.io, t);
            s.model.tabs.openNewTab(o.dir, o.select) catch {};
            // A folder: what the caller had selected there (Explorer's
            // "Show in folder" with several items).
            if (o.select == null) glue.shell_actions.captureSelection(s.model, o.dir);
        }
        if (m.ex.services) |svc| if (svc.hidden) {
            svc.hidden = false;
            svc.search.setIdle(false);
        };
        s.win.show();
        s.win.focus();
        m.ex.redraw();
    }

    fn onAppearance(m: *Main, dark: bool) void {
        m.ex.system_dark = dark;
        m.ex.redraw();
    }
};

/// The window material of the backdrop preference.
fn materialOf(ex: *const glue.Explorer) myzig.Material {
    return switch (ex.prefs.window_backdrop) {
        .none => .none,
        .window => .sidebar,
        .sidebar => .under_window,
    };
}

/// The arguments meant for the app (myzig's own `--myzig-*` flags and
/// `--background` dropped).
fn userArgs(args: []const []const u8) []const []const u8 {
    var n: usize = 0;
    for (args) |a| {
        if (std.mem.startsWith(u8, a, "--myzig-") or std.mem.eql(u8, a, background_flag)) break;
        n += 1;
    }
    return args[0..n];
}

/// The login item's flag: start hidden in the tray.
const background_flag = "--background";

fn hasFlag(args: []const []const u8, flag: []const u8) bool {
    for (args) |a| if (std.mem.eql(u8, a, flag)) return true;
    return false;
}

var jobs_main: ?*Main = null;

fn redrawFromJobs() void {
    const m = jobs_main orelse return;
    Main.redrawAll(m);
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const arena = init.arena.allocator();
    var m: Main = .{ .gpa = gpa, .io = io, .app = undefined };
    m.app = try myzig.App.create(init, .{
        .name = app_name,
        .id = "io.github.hunghg255.myexplorer",
        .on_second_instance = .of(&m, Main.onSecondInstance),
        .on_appearance = .of(&m, Main.onAppearance),
    });
    defer m.app.destroy();
    if (!m.app.requestSingleInstanceLock()) return;

    jobs_main = &m;
    jobs.init(io, redrawFromJobs);
    defer jobs.deinit();
    icons_more.install();

    const config = myzig.appPath(gpa, .config, app_name) catch null;
    defer if (config) |p| gpa.free(p);
    if (config) |p| std.Io.Dir.cwd().createDirPath(io, p) catch {};
    m.ex = try glue.Explorer.create(gpa, io, .{ .config_dir = config, .hooks = m.hooks(), .prewarm_icons = true });
    defer m.ex.destroy();
    m.alive = true;
    m.ex.system_dark = myzig.isDark();
    m.material = materialOf(m.ex);

    // The launch target: `myexplorer [path] [/select,path] [--background]`.
    const all = try init.minimal.args.toSlice(arena);
    const rest = if (all.len > 0) all[1..] else all;
    const args = userArgs(rest);
    const net = updater_net.Net.create(gpa, io, .{ .current = build_options.version }) catch null;
    defer if (net) |n| n.destroy();
    m.ex.services = try glue.services.Services.create(m.ex, .{
        .app = m.app,
        .version = build_options.version,
        .packaged = builtin.mode != .debug,
        .update_source = if (net) |n| n.source() else null,
        .search = .{ .args = args },
        .settings = .{ .git = @import("glue/git_hooks.zig").of(m.ex) },
    });
    defer {
        m.ex.services.?.destroy();
        m.ex.services = null;
    }
    // Windows close and jobs finish before the services and the Explorer go.
    defer m.shutdown();
    // Launched at login: hidden in the tray (when there is one to bring it back).
    m.start_hidden = hasFlag(rest, background_flag) and m.ex.prefs.minimize_to_tray;

    var folder_target: ?[]const u8 = null;
    if (try glue.launch.parse(arena, args, cwd(io, arena))) |t| {
        const o = glue.launch.resolve(io, t);
        if (m.ex.registry.find("main")) |spec| {
            spec.initial_path = try gpa.dupe(u8, o.dir);
            if (o.select) |s| spec.select_path = try gpa.dupe(u8, s);
            spec.skip_session_restore = true;
        }
        if (o.select == null) folder_target = o.dir;
    }
    try m.open("main");
    if (folder_target) |dir| if (m.slots.items.len > 0) glue.shell_actions.captureSelection(m.slots.items[0].model, dir);
    m.app.run() catch |e| {
        std.log.err("the app stopped: {s}", .{@errorName(e)});
        return e;
    };
    if (m.ex.services) |s| s.onQuit();
}

fn cwd(io: std.Io, arena: std.mem.Allocator) []const u8 {
    return std.process.currentPathAlloc(io, arena) catch ".";
}

test {
    _ = @import("tests.zig");
}
