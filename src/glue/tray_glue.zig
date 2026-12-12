//! The tray icon (VeloFiles AppRuntime tray): shown while
//! `minimize_to_tray` is on, so closing the last window keeps the app
//! running. Menu: Open MyExplorer, New Window, Quick Launcher (when quick
//! search is on), the update item (Check for Updates / Update Available /
//! Downloading / Restart to Install), Settings, Quit; its tooltip follows
//! the update state. `menu` builds the items (tested); `sync` puts them on
//! a `myzig.Tray` when there is an app.
const std = @import("std");
const myzig = @import("myzig");
const app = @import("../app/app.zig");
const L = @import("../i18n/i18n.zig").L;

pub const Action = enum { open_app, new_window, launcher, update, settings, quit };

pub const Item = struct {
    action: ?Action = null,
    label: []const u8 = "",
    accelerator: []const u8 = "",
    separator: bool = false,
};

pub const State = struct {
    quick_search: bool,
    launcher_keys: []const u8 = "Alt+Space",
    update: app.updater.Tray,
    /// The update's version ("" when none).
    version: []const u8 = "",
};

pub const max_items = 9;

/// The menu and tooltip of a state; labels in `buf`'s allocator.
pub fn menu(a: std.mem.Allocator, st: State, out: *[max_items]Item) ![]Item {
    var n: usize = 0;
    out[n] = .{ .action = .open_app, .label = L.tray.text(.openApp) };
    n += 1;
    out[n] = .{ .action = .new_window, .label = L.tray.text(.newWindow), .accelerator = "Ctrl+N" };
    n += 1;
    if (st.quick_search) {
        out[n] = .{ .action = .launcher, .label = L.tray.text(.quickLauncher), .accelerator = st.launcher_keys };
        n += 1;
    }
    out[n] = .{ .separator = true };
    n += 1;
    out[n] = .{ .action = .update, .label = try updateLabel(a, st) };
    n += 1;
    out[n] = .{ .action = .settings, .label = L.tray.text(.settings), .accelerator = "Ctrl+," };
    n += 1;
    out[n] = .{ .separator = true };
    n += 1;
    out[n] = .{ .action = .quit, .label = L.tray.text(.quitApp) };
    n += 1;
    return out[0..n];
}

fn pctText(buf: *[8]u8, pct: ?u8) []const u8 {
    return std.fmt.bufPrint(buf, "{d}", .{pct orelse 0}) catch "";
}

fn updateLabel(a: std.mem.Allocator, st: State) ![]const u8 {
    var pb: [8]u8 = undefined;
    return switch (st.update.which) {
        .idle => L.tray.text(.checkUpdates),
        .available => L.tray.alloc(a, .updateAvailableMenu, .{ .version = st.version }),
        .downloading => L.tray.alloc(a, .updateDownloadingMenu, .{ .version = st.version }),
        .downloading_pct => L.tray.alloc(a, .updateDownloadingPctMenu, .{ .version = st.version, .pct = pctText(&pb, st.update.pct) }),
        .ready => L.tray.alloc(a, .updateReadyMenu, .{ .version = st.version }),
    };
}

pub fn tooltip(a: std.mem.Allocator, st: State) ![]const u8 {
    var pb: [8]u8 = undefined;
    return switch (st.update.which) {
        .idle => "MyExplorer",
        .available => L.tray.alloc(a, .tooltipUpdateAvailable, .{ .version = st.version }),
        .downloading => L.tray.alloc(a, .tooltipUpdateDownloading, .{ .version = st.version }),
        .downloading_pct => L.tray.alloc(a, .tooltipUpdateDownloadingPct, .{ .version = st.version, .pct = pctText(&pb, st.update.pct) }),
        .ready => L.tray.alloc(a, .tooltipUpdateReady, .{ .version = st.version }),
    };
}

/// What the menu's items do (set by the services).
pub const Handler = struct {
    ctx: ?*anyopaque = null,
    func: ?*const fn (ctx: ?*anyopaque, a: Action) void = null,
};

pub const TrayGlue = struct {
    gpa: std.mem.Allocator,
    app: ?*myzig.App = null,
    tray: ?*myzig.Tray = null,
    handler: Handler = .{},
    /// The labels of the menu shown (kept until the next one is).
    arena: std.heap.ArenaAllocator,
    slots: [max_items]Slot = undefined,
    sig: u64 = 0,
    icon: []const u8 = "",

    const Slot = struct { g: *TrayGlue, action: Action };

    pub fn init(gpa: std.mem.Allocator, a: ?*myzig.App) TrayGlue {
        return .{ .gpa = gpa, .app = a, .arena = .init(gpa) };
    }

    pub fn deinit(g: *TrayGlue) void {
        g.hide();
        g.arena.deinit();
    }

    fn hide(g: *TrayGlue) void {
        const tr = g.tray orelse return;
        if (g.app) |a| a.removeTray(tr);
        g.tray = null;
        g.sig = 0;
    }

    /// Shows, updates or removes the icon. Cheap when nothing changed.
    pub fn sync(g: *TrayGlue, show: bool, st: State) void {
        if (!show) return g.hide();
        const a = g.app orelse return;
        var h = std.hash.Wyhash.init(3);
        h.update(std.mem.asBytes(&st.quick_search));
        h.update(std.mem.asBytes(&st.update));
        h.update(st.version);
        h.update(st.launcher_keys);
        h.update(std.mem.asBytes(&myzig.i18n.localeGeneration()));
        const sig = h.final() | 1;
        if (sig == g.sig and g.tray != null) return;
        var next: std.heap.ArenaAllocator = .init(g.gpa);
        const na = next.allocator();
        var items: [max_items]Item = undefined;
        const list = menu(na, st, &items) catch return next.deinit();
        const tip = tooltip(na, st) catch "MyExplorer";
        const native = na.alloc(myzig.MenuItem, list.len) catch return next.deinit();
        for (list, native, 0..) |it, *o, i| {
            if (it.separator) {
                o.* = myzig.MenuItem.separator;
                continue;
            }
            g.slots[i] = .{ .g = g, .action = it.action.? };
            o.* = .{ .label = it.label, .accelerator = it.accelerator, .click = myzig.MenuClick.of(&g.slots[i], clicked) };
        }
        if (g.tray) |tr| {
            tr.setMenu("myexplorer", native) catch {};
            tr.setTooltip(tip);
        } else {
            g.tray = a.newTray(.{ .id = "main", .tooltip = tip, .icon = g.icon, .menu = native, .on_click = .of(g, leftClick) }) catch {
                next.deinit();
                return;
            };
        }
        g.arena.deinit();
        g.arena = next;
        g.sig = sig;
    }

    fn clicked(s: *Slot, _: *myzig.menu.Item) void {
        s.g.fire(s.action);
    }

    fn leftClick(g: *TrayGlue, _: *myzig.Tray) void {
        g.fire(.open_app);
    }

    fn fire(g: *TrayGlue, a: Action) void {
        if (g.handler.func) |f| f(g.handler.ctx, a);
    }
};

const t = std.testing;

test "the tray menu follows quick search and the update state" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var items: [max_items]Item = undefined;
    const idle = try menu(a, .{ .quick_search = false, .update = app.updater.describeTray(.idle, "", null) }, &items);
    try t.expectEqual(@as(usize, 7), idle.len);
    try t.expectEqualStrings("Check for Updates…", idle[3].label);
    const dl = try menu(a, .{ .quick_search = true, .update = app.updater.describeTray(.downloading, "1.2.0", 40), .version = "1.2.0" }, &items);
    try t.expectEqual(@as(usize, 8), dl.len);
    try t.expectEqual(Action.launcher, dl[2].action.?);
    try t.expectEqualStrings("Downloading v1.2.0 (40%)…", dl[4].label);
    const ready = app.updater.describeTray(.ready, "1.2.0", null);
    try t.expectEqualStrings("MyExplorer — Update v1.2.0 ready to install", try tooltip(a, .{ .quick_search = true, .update = ready, .version = "1.2.0" }));
    var g = TrayGlue.init(t.allocator, null);
    defer g.deinit();
    g.sync(true, .{ .quick_search = true, .update = ready, .version = "1.2.0" });
    try t.expect(g.tray == null);
}
