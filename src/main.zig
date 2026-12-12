//! myexplorer: entry point. `myexplorer [path] [/select,path]`.
//!
//! Creates the app (one instance: later launches hand their target over),
//! the job workers, the Explorer model (glue) and its windows; the model
//! reaches the platform through hooks: redraws, the tick timer, native
//! windows, opening files and the clipboard.
const std = @import("std");
const myzig = @import("myzig");
const jobs = @import("core/jobs.zig");
const glue = @import("glue/glue.zig");
const root_view = @import("ui/root.zig");
const icons = @import("ui/icons.zig");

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
        };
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
            .on_drop = .of(slot, onDrop),
            .content = .{ .view = .init(model, root_view.view) },
        });
        model.native = slot.win;
        try m.slots.append(m.gpa, slot);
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
        m.ex.closeWindow(slot.model);
        m.gpa.destroy(slot);
    }

    /// Files dropped from other apps: copied into the active pane's folder.
    fn onDrop(slot: *Slot, _: *myzig.Window, paths: []const []const u8) void {
        const w = slot.model;
        glue.actions.dropInto(w, paths, w.tabs.currentPath(), true);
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
        }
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

/// The arguments meant for the app (myzig's own `--myzig-*` flags dropped).
fn userArgs(args: []const []const u8) []const []const u8 {
    var n: usize = 0;
    for (args) |a| {
        if (std.mem.startsWith(u8, a, "--myzig-")) break;
        n += 1;
    }
    return args[0..n];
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
        .id = "dev.myexplorer.app",
        .on_second_instance = .of(&m, Main.onSecondInstance),
        .on_appearance = .of(&m, Main.onAppearance),
    });
    defer m.app.destroy();
    if (!m.app.requestSingleInstanceLock()) return;

    jobs_main = &m;
    jobs.init(io, redrawFromJobs);
    defer jobs.deinit();
    icons.install();

    const config = myzig.appPath(gpa, .config, app_name) catch null;
    defer if (config) |p| gpa.free(p);
    if (config) |p| std.Io.Dir.cwd().createDirPath(io, p) catch {};
    m.ex = try glue.Explorer.create(gpa, io, .{ .config_dir = config, .hooks = m.hooks() });
    defer m.ex.destroy();
    m.ex.system_dark = myzig.isDark();
    m.material = materialOf(m.ex);

    // The launch target: `myexplorer [path] [/select,path]`.
    const all = try init.minimal.args.toSlice(arena);
    const args = userArgs(if (all.len > 0) all[1..] else all);
    const cwd = std.process.currentPathAlloc(io, arena) catch ".";
    if (try glue.launch.parse(arena, args, cwd)) |t| {
        const o = glue.launch.resolve(io, t);
        if (m.ex.registry.find("main")) |spec| {
            spec.initial_path = try gpa.dupe(u8, o.dir);
            if (o.select) |s| spec.select_path = try gpa.dupe(u8, s);
            spec.skip_session_restore = true;
        }
    }
    try m.open("main");
    try m.app.run();
    // Windows still open as the app quits: their sessions are saved.
    while (m.slots.items.len > 0) m.slots.items[m.slots.items.len - 1].win.close();
    m.slots.deinit(gpa);
}

test {
    _ = @import("tests.zig");
}
