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
const app = @import("app/app.zig");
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
    /// Decides what a second launch opens (single-window mode, tray).
    relaunch: app.windows.RelaunchCoordinator = .{},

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
    /// saved), asks every long-lived worker to stop (watchers, scans,
    /// transfers, the search index), then stops the jobs and runs the
    /// results they posted, so that nothing touches the Explorer after it
    /// is destroyed and every job frees what it holds (also when `run`
    /// failed, as a failing `--myzig-script` step makes it). Watchers
    /// still blocked in an OS wait would otherwise keep `jobs.deinit`
    /// waiting forever, and the process the single-instance lock.
    fn shutdown(m: *Main) void {
        while (m.slots.items.len > 0) m.slots.items[m.slots.items.len - 1].win.close();
        m.slots.deinit(m.gpa);
        m.slots = .empty;
        stopWorkers(m.ex);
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
            .focus => {
                m.ex.registry.setFocused(slot.model.id);
                m.ex.onFocus(true);
            },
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

    /// Another launch handed its command line over (VeloFiles'
    /// RelaunchCoordinator): with no window on screen (or none at all, or
    /// hidden in the tray) the active one comes back; otherwise a new
    /// window opens, or with single-window mode a new tab of the active
    /// window. A target opens in the active window in single-window mode
    /// or when none was on screen, else in a new window.
    fn onSecondInstance(m: *Main, si: myzig.SecondInstance) void {
        const target = glue.launch.parse(m.gpa, userArgs(si.args), si.working_dir) catch null;
        defer if (target) |t| m.gpa.free(t.path);
        const hidden = if (m.ex.services) |svc| svc.hidden else false;
        const visible = m.slots.items.len > 0 and !hidden;
        const steps = m.relaunch.handleSecondInstance(m.ex.now(), visible, m.ex.prefs.single_window_mode, target != null);
        for (steps.slice()) |step| switch (step) {
            .show => m.showActive(),
            .new_tab => if (m.activeSlot()) |s| s.model.tabs.openNewTab(null, null) catch {},
            .new_window => m.ex.openWindow(.{}) catch {},
            .target_in_active => m.openTarget(glue.launch.resolve(m.io, target.?), false),
            .target_in_new_window => m.openTarget(glue.launch.resolve(m.io, target.?), true),
        };
        m.ex.redraw();
    }

    /// The focused window, else the last one opened.
    fn activeSlot(m: *Main) ?*Slot {
        const id = m.ex.registry.currentId();
        for (m.slots.items) |s| if (std.mem.eql(u8, s.model.id, id)) return s;
        return if (m.slots.items.len > 0) m.slots.items[m.slots.items.len - 1] else null;
    }

    /// Brings the active window back (from the tray too); opens one when
    /// there is none.
    fn showActive(m: *Main) void {
        if (m.ex.services) |svc| if (svc.hidden) {
            svc.hidden = false;
            svc.search.setIdle(false);
        };
        const s = m.activeSlot() orelse {
            m.ex.openWindow(.{}) catch {};
            return;
        };
        s.win.show();
        s.win.focus();
    }

    /// Opens a launch target in a new tab of the active window, or in a
    /// new window. A folder also selects what the caller had selected
    /// there (Explorer's "Show in folder" with several items).
    fn openTarget(m: *Main, o: glue.launch.Open, new_window: bool) void {
        if (new_window or m.slots.items.len == 0) {
            const before = m.slots.items.len;
            m.ex.openWindow(.{ .initial_path = o.dir, .select_path = o.select }) catch return;
            if (m.slots.items.len > before) {
                const s = m.slots.items[m.slots.items.len - 1];
                if (o.select == null) glue.shell_actions.captureSelection(s.model, o.dir);
            }
            m.showActive();
            return;
        }
        const s = m.activeSlot() orelse return;
        s.model.tabs.openNewTab(o.dir, o.select) catch {};
        if (o.select == null) glue.shell_actions.captureSelection(s.model, o.dir);
        m.showActive();
    }

    fn onAppearance(m: *Main, dark: bool) void {
        m.ex.system_dark = dark;
        m.ex.redraw();
    }
};

/// Asks every long-lived worker of the Explorer and its services to
/// stop, without freeing anything (see `Main.shutdown`).
fn stopWorkers(ex: *glue.Explorer) void {
    ex.stopWorkers();
    if (ex.services) |s| if (s.search.engine) |e| e.stopIndex();
}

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
