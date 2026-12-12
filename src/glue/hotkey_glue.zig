//! The global wake hotkey (VeloFiles `GlobalShortcut`): registered while
//! quick search and `global_hotkey_enabled` are on, with the chosen combo,
//! through myzig's hotkeys (`App.registerHotkey`: RegisterHotKey on
//! Windows). A combo another app holds becomes `err = .in_use`, which the
//! Settings card words as `launcher.hotkeyInUse`.
const std = @import("std");
const myzig = @import("myzig");
const app = @import("../app/app.zig");
const Combo = app.prefs.HotkeyCombo;

/// The keys of a combo, as myzig parses them and as Settings shows them.
pub fn keys(c: Combo) []const u8 {
    return switch (c) {
        .@"alt+space" => "Alt+Space",
        .@"ctrl+shift+space" => "Ctrl+Shift+Space",
        .@"ctrl+alt+space" => "Ctrl+Alt+Space",
        .@"alt+q" => "Alt+Q",
    };
}

pub const Error = union(enum) {
    /// Another app has the combo (or the system refused it).
    in_use: Combo,
    /// Anything else, by its error name.
    raw: []const u8,
};

/// How shortcuts are registered: the app's, or a test's.
pub const Backend = struct {
    ctx: *anyopaque,
    register: *const fn (ctx: *anyopaque, keys: []const u8, h: myzig.Handler(void)) anyerror!u32,
    unregister: *const fn (ctx: *anyopaque, id: u32) void,

    /// The app's global shortcuts.
    pub fn ofApp(a: *myzig.App) Backend {
        const S = struct {
            fn reg(ctx: *anyopaque, k: []const u8, h: myzig.Handler(void)) anyerror!u32 {
                const ap: *myzig.App = @ptrCast(@alignCast(ctx));
                return ap.registerHotkey(k, h);
            }
            fn unreg(ctx: *anyopaque, id: u32) void {
                const ap: *myzig.App = @ptrCast(@alignCast(ctx));
                ap.unregisterHotkey(id);
            }
        };
        return .{ .ctx = a, .register = S.reg, .unregister = S.unreg };
    }
};

pub const Hotkeys = struct {
    backend: ?Backend = null,
    /// Runs when the hotkey is pressed (main thread).
    on_press: ?myzig.Handler(void) = null,
    id: ?u32 = null,
    combo: ?Combo = null,
    /// The combo that failed, and why; cleared by a later success.
    err: ?Error = null,
    /// The combo last asked for (null: none), to register only on change.
    wanted: ?Combo = null,
    version: u32 = 0,

    pub fn deinit(h: *Hotkeys) void {
        h.unregister();
    }

    fn unregister(h: *Hotkeys) void {
        const id = h.id orelse return;
        if (h.backend) |b| b.unregister(b.ctx, id);
        h.id = null;
        h.combo = null;
    }

    /// Follows the prefs (cheap: call each frame or tick).
    pub fn sync(h: *Hotkeys, p: *const app.prefs.Prefs) void {
        const want: ?Combo = if (p.quick_search_enabled and p.global_hotkey_enabled) p.global_hotkey_combo else null;
        if (want == h.wanted) return;
        h.wanted = want;
        h.apply(want);
    }

    /// Tries again (Settings: the combo was freed by the other app).
    pub fn retry(h: *Hotkeys) void {
        h.apply(h.wanted);
    }

    fn apply(h: *Hotkeys, want: ?Combo) void {
        h.version +%= 1;
        h.unregister();
        h.err = null;
        const c = want orelse return;
        const b = h.backend orelse return;
        const handler = myzig.Handler(void).of(h, pressed);
        h.id = b.register(b.ctx, keys(c), handler) catch |e| {
            h.err = switch (e) {
                error.Unavailable => .{ .in_use = c },
                else => .{ .raw = @errorName(e) },
            };
            return;
        };
        h.combo = c;
    }

    fn pressed(h: *Hotkeys, _: void) void {
        if (h.on_press) |f| f.call({});
    }
};

const t = std.testing;

const Fake = struct {
    taken: ?[]const u8 = null,
    ids: u32 = 0,
    live: u32 = 0,
    last: ?myzig.Handler(void) = null,

    fn backend(f: *Fake) Backend {
        return .{ .ctx = f, .register = reg, .unregister = unreg };
    }
    fn reg(ctx: *anyopaque, k: []const u8, hd: myzig.Handler(void)) anyerror!u32 {
        const f: *Fake = @ptrCast(@alignCast(ctx));
        if (f.taken) |x| if (std.mem.eql(u8, x, k)) return error.Unavailable;
        f.ids += 1;
        f.live += 1;
        f.last = hd;
        return f.ids;
    }
    fn unreg(ctx: *anyopaque, _: u32) void {
        const f: *Fake = @ptrCast(@alignCast(ctx));
        f.live -= 1;
    }
};

test "the hotkey follows the prefs and reports a combo in use" {
    var prefs = try app.prefs.Prefs.init(t.allocator, &.{});
    defer prefs.deinit();
    var fake: Fake = .{ .taken = "Alt+Space" };
    var presses: u32 = 0;
    const P = struct {
        fn on(n: *u32, _: void) void {
            n.* += 1;
        }
    };
    var h: Hotkeys = .{ .backend = fake.backend(), .on_press = .of(&presses, P.on) };
    defer h.deinit();
    h.sync(&prefs);
    try t.expectEqual(@as(?u32, null), h.id);
    prefs.set(.global_hotkey_enabled, true);
    h.sync(&prefs);
    try t.expect(h.err != null and h.err.? == .in_use);
    try t.expectEqual(@as(u32, 0), fake.live);
    prefs.set(.global_hotkey_combo, .@"ctrl+alt+space");
    h.sync(&prefs);
    try t.expect(h.err == null);
    try t.expectEqual(@as(?Combo, .@"ctrl+alt+space"), h.combo);
    try t.expectEqual(@as(u32, 1), fake.live);
    fake.last.?.call({});
    try t.expectEqual(@as(u32, 1), presses);
    prefs.set(.quick_search_enabled, false);
    h.sync(&prefs);
    try t.expectEqual(@as(u32, 0), fake.live);
    try t.expectEqualStrings("Ctrl+Shift+Space", keys(.@"ctrl+shift+space"));
}
