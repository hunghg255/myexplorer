# Wiring Settings, Launcher, banners and services

The pieces are committed (src/ui/settings, src/ui/launcher, src/ui/banners,
src/ui/icons_more.zig, src/glue/services.zig and friends) but not wired.

## build.zig (after `root.addOptions(...)`)

```zig
const updater_mod = b.createModule(.{
    .root_source_file = dep.path("plugins/updater/src/updater.zig"),
    .target = target, .optimize = optimize,
    .imports = &.{ .{ .name = "myzig", .module = myzig }, .{ .name = "mainthread", .module = mainthread } },
});
root.addImport("updater", updater_mod);
```

## glue/explorer.zig and glue/glue.zig

- `Explorer`: `services: ?*@import("services.zig").Services = null,`
- glue.zig: `pub const services = @import("services.zig");`

## main.zig

- Imports: `build_options`, `ui/icons_more.zig`, `glue/updater_net.zig`.
- `icons.install()` becomes `icons_more.install()`.
- After `args` is computed and `m.ex.system_dark` set:

```zig
const net = updater_net.Net.create(gpa, io, .{ .current = build_options.version }) catch null;
defer if (net) |n| n.destroy();
m.ex.services = try glue.services.Services.create(m.ex, .{
    .app = m.app, .version = build_options.version,
    .packaged = @import("builtin").mode != .Debug,
    .update_source = if (net) |n| n.source() else null,
    .search = .{ .args = args },
    .settings = .{ .git = @import("glue/git_hooks.zig").of(m.ex) },
});
defer { m.ex.services.?.destroy(); m.ex.services = null; }
```

- After `try m.app.run();`: `if (m.ex.services) |s| s.onQuit();`
- Window options: `.on_close_request = .of(slot, onCloseRequest)` with
  `fn onCloseRequest(slot: *Slot, _: *myzig.Window) bool { const s = slot.main.ex.services orelse return true; return s.closeRequest(slot.model); }`
- `--background` (launch at login): start hidden in the tray.

## glue/tick.zig

- `busy()`: before the `watch_ms` line
  `const svc_ms: ?u64 = if (ex.services) |s| s.nextDelay(ex.now()) else null;`
  `if (svc_ms) |d| if (d <= watch_ms) return @max(d, 10);`
  and before the final `return null;`: `if (svc_ms) |d| return d;`
- `tick()`: before `persistence.save(ex);`: `if (ex.services) |s| changed = s.tick(now) or changed;`

## ui/root.zig

- Import settings/settings.zig, launcher/launcher.zig, banners/banners.zig, ../glue/settings_glue.zig.
- `applyTheme`, before `theme.apply`: `look.theme.font = settings_glue.fontFamily(&ex.prefs);`
- `view()` after applyTheme: `if (w.ex.services) |s| s.sync();`
- `view()` after `shell.overlays.view(w, c);`: `if (w.ex.services) |s| { launcher_ui.modal(&s.search, w, c); banners.releaseNotes(s, c); }`
- `main()` after the command bar: `if (w.ex.services) |s| { banners.serviceUpdate(s, c); if (app.paths.isSettingsView(path)) return settings_ui.view(s, w, c); }`

## ui/shell/keymap.zig

- Window level: `if (sc(c, ' ', .{ .alt = true })) { if (ex.services) |s| s.toggleLauncher(w); return; }`
- `modal(w)`: `if (w.ex.services) |s| if (s.search.launcher.open and !w.ex.prefs.floating_launcher) return true;`

## Optional

- Sidebar update pill when `s.updates.tray().badge`; click → `s.openSettings(.about)`.
