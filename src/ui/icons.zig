//! Icons: every name VeloFiles' `Icon` uses (`src/ui/Icon.tsx`), mapped to
//! Lucide's SVGs shipped with myzig, plus the ones drawn here (the Linux
//! penguin, git status badges). `install()` hands them to myzig, so
//! `ui.icon(c, "folder-open", ...)` draws them, and widgets of myzig too.
//!
//!     icons.install(); // once, before the first frame
//!     icons.icon(c, "trash-2", .{ .tone = .destructive });
//!     const fi = icons.forFile("main.zig", false, .code);
//!     icons.icon(c, fi.name, .{ .tone = fi.tone, .size = 15 });
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const theme = @import("theme.zig");

const Pair = struct { []const u8, []const u8 };

fn lucide(comptime name: []const u8) []const u8 {
    return ui.lucide.svg(name);
}

/// VeloFiles' names and Lucide's file for each (newer Lucide names differ
/// for a few: home is house, more-horizontal is ellipsis, alert-circle is
/// circle-alert, file-braces is file-json).
const names = [_]Pair{
    .{ "arrow-left", lucide("arrow-left") },
    .{ "arrow-left-right", lucide("arrow-left-right") },
    .{ "arrow-right", lucide("arrow-right") },
    .{ "arrow-up", lucide("arrow-up") },
    .{ "arrow-up-down", lucide("arrow-up-down") },
    .{ "refresh-cw", lucide("refresh-cw") },
    .{ "chevron-left", lucide("chevron-left") },
    .{ "chevron-right", lucide("chevron-right") },
    .{ "chevron-down", lucide("chevron-down") },
    .{ "chevron-up", lucide("chevron-up") },
    .{ "home", lucide("house") },
    .{ "hard-drive", lucide("hard-drive") },
    .{ "monitor", lucide("monitor") },
    .{ "download", lucide("download") },
    .{ "file-text", lucide("file-text") },
    .{ "image", lucide("image") },
    .{ "music", lucide("music") },
    .{ "film", lucide("film") },
    .{ "plus", lucide("plus") },
    .{ "folder-plus", lucide("folder-plus") },
    .{ "file-plus", lucide("file-plus") },
    .{ "scissors", lucide("scissors") },
    .{ "copy", lucide("copy") },
    .{ "clipboard-paste", lucide("clipboard-paste") },
    .{ "pencil", lucide("pencil") },
    .{ "trash-2", lucide("trash-2") },
    .{ "search", lucide("search") },
    .{ "x", lucide("x") },
    .{ "check", lucide("check") },
    .{ "more-horizontal", lucide("ellipsis") },
    .{ "external-link", lucide("external-link") },
    .{ "eye", lucide("eye") },
    .{ "eye-off", lucide("eye-off") },
    .{ "list", lucide("list") },
    .{ "layout-grid", lucide("layout-grid") },
    .{ "columns-2", lucide("columns-2") },
    .{ "columns-3", lucide("columns-3") },
    .{ "panel-left", lucide("panel-left") },
    .{ "panel-right", lucide("panel-right") },
    .{ "sun", lucide("sun") },
    .{ "moon", lucide("moon") },
    .{ "contrast", lucide("contrast") },
    .{ "folder", lucide("folder") },
    .{ "file", lucide("file") },
    .{ "file-code", lucide("file-code") },
    .{ "file-braces", lucide("file-json") },
    .{ "file-cog", lucide("file-cog") },
    .{ "file-lock", lucide("file-lock") },
    .{ "file-terminal", lucide("file-terminal") },
    .{ "file-spreadsheet", lucide("file-spreadsheet") },
    .{ "file-diff", lucide("file-diff") },
    .{ "file-type", lucide("file-type") },
    .{ "file-image", lucide("file-image") },
    .{ "file-audio", lucide("file-audio") },
    .{ "file-video", lucide("file-video") },
    .{ "file-archive", lucide("file-archive") },
    .{ "book-open", lucide("book-open") },
    .{ "database", lucide("database") },
    .{ "git-branch", lucide("git-branch") },
    .{ "grip-vertical", lucide("grip-vertical") },
    .{ "minus", lucide("minus") },
    .{ "terminal", lucide("terminal") },
    .{ "info", lucide("info") },
    .{ "alert-circle", lucide("circle-alert") },
    .{ "pin", lucide("pin") },
    .{ "pin-off", lucide("pin-off") },
    .{ "settings", lucide("settings") },
    .{ "zap", lucide("zap") },
    .{ "calculator", lucide("calculator") },
    .{ "shield", lucide("shield") },
    .{ "command", lucide("command") },
    .{ "corner-down-left", lucide("corner-down-left") },
    .{ "app-window", lucide("app-window") },
    .{ "folder-open", lucide("folder-open") },
    .{ "folder-input", lucide("folder-input") },
    .{ "folder-symlink", lucide("folder-symlink") },
    .{ "inbox", lucide("inbox") },
    .{ "link-2", lucide("link-2") },
    .{ "keyboard", lucide("keyboard") },
    .{ "star", lucide("star") },
    .{ "undo-2", lucide("undo-2") },
    .{ "redo-2", lucide("redo-2") },
    .{ "play", lucide("play") },
    .{ "pause", lucide("pause") },
    .{ "volume-2", lucide("volume-2") },
    .{ "volume-x", lucide("volume-x") },
    .{ "repeat", lucide("repeat") },
    .{ "rotate-ccw", lucide("rotate-ccw") },
    .{ "rotate-cw", lucide("rotate-cw") },
    .{ "tag", lucide("tag") },
    .{ "chart-pie", lucide("chart-pie") },
    .{ "circle-arrow-up", lucide("circle-arrow-up") },
    .{ "cloud", lucide("cloud") },
    .{ "cloud-download", lucide("cloud-download") },
    .{ "loader-circle", lucide("loader-circle") },
    .{ "lock", lucide("lock") },
    .{ "linux", tux },
    // Git status badge layers (16-unit grid), drawn stacked by `gitBadge`.
    .{ "git.halo.circle", svg16("<circle cx=\"8\" cy=\"8\" r=\"7.5\" fill=\"currentColor\"/>") },
    .{ "git.fill.circle", svg16("<circle cx=\"8\" cy=\"8\" r=\"6.35\" fill=\"currentColor\"/>") },
    .{ "git.halo.triangle", svg16("<path d=\"M6.75 1.8C7.3 0.85 8.7 0.85 9.25 1.8L14.85 11.95C15.38 12.92 14.68 14.1 13.58 14.1H2.42C1.32 14.1 0.62 12.92 1.15 11.95L6.75 1.8Z\" fill=\"currentColor\"/>") },
    .{ "git.fill.triangle", svg16("<path d=\"M7.12 2.95C7.51 2.25 8.49 2.25 8.88 2.95L13.68 11.65C14.05 12.32 13.57 13.15 12.8 13.15H3.2C2.43 13.15 1.95 12.32 2.32 11.65L7.12 2.95Z\" fill=\"currentColor\"/>") },
    .{ "git.glyph.clean", svg16("<path d=\"M5.05 8.25L7.05 10.25L11.15 5.9\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"1.8\" stroke-linecap=\"round\" stroke-linejoin=\"round\"/>") },
    .{ "git.glyph.modified", svg16("<rect x=\"7.1\" y=\"4.35\" width=\"1.8\" height=\"4.55\" rx=\"0.9\" fill=\"currentColor\"/><circle cx=\"8\" cy=\"11.05\" r=\"1.0\" fill=\"currentColor\"/>") },
    .{ "git.glyph.conflict", svg16("<rect x=\"7.18\" y=\"5.65\" width=\"1.64\" height=\"3.75\" rx=\"0.82\" fill=\"currentColor\"/><circle cx=\"8\" cy=\"11.15\" r=\"0.92\" fill=\"currentColor\"/>") },
    .{ "git.glyph.added", svg16("<rect x=\"7.15\" y=\"4.65\" width=\"1.7\" height=\"6.7\" rx=\"0.85\" fill=\"currentColor\"/><rect x=\"4.65\" y=\"7.15\" width=\"6.7\" height=\"1.7\" rx=\"0.85\" fill=\"currentColor\"/>") },
    .{ "git.glyph.minus", svg16("<rect x=\"4.7\" y=\"7.15\" width=\"6.6\" height=\"1.7\" rx=\"0.85\" fill=\"currentColor\"/>") },
    .{ "git.glyph.untracked", svg16("<path d=\"M6.25 6.4C6.25 5.3 7.05 4.55 8.1 4.55C9.15 4.55 9.9 5.15 9.9 6.05C9.9 6.75 9.45 7.2 8.8 7.6C8.25 7.92 8 8.25 8 8.85\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"1.55\" stroke-linecap=\"round\"/><circle cx=\"8\" cy=\"11.15\" r=\"0.95\" fill=\"currentColor\"/>") },
};

/// VeloFiles' Linux penguin (Lucide style, 24 grid).
const tux = "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"24\" height=\"24\" viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"2\" stroke-linecap=\"round\" stroke-linejoin=\"round\">" ++
    "<path d=\"M8.5 8.5V7a3.5 3.5 0 0 1 7 0v1.5c2 1.8 3.5 4.8 3.5 7.5 0 2.2-1.5 3.5-3.5 3.5h-7C6.5 19.5 5 18.2 5 16c0-2.7 1.5-5.7 3.5-7.5Z\"/>" ++
    "<path d=\"M9 19.5c-.5-1.2-.5-3.5.5-5.2a3.2 3.2 0 0 1 5 0c1 1.7 1 4 .5 5.2\"/>" ++
    "<path d=\"M10.5 9.2 12 10.6l1.5-1.4\"/><path d=\"M10.2 6.8h.01\"/><path d=\"M13.8 6.8h.01\"/>" ++
    "<path d=\"M7 21h3.5\"/><path d=\"M13.5 21H17\"/></svg>";

fn svg16(comptime body: []const u8) []const u8 {
    return "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"16\" height=\"16\" viewBox=\"0 0 16 16\">" ++ body ++ "</svg>";
}

const map = std.StaticStringMap([]const u8).initComptime(names);

/// The SVG of icon `name`, null for one not here (myzig's own then).
pub fn lookup(name: []const u8) ?[]const u8 {
    return map.get(name);
}

/// Whether `name` is one of ours.
pub fn has(name: []const u8) bool {
    return map.has(name);
}

/// Hands the icons to myzig: call once before the first frame.
pub fn install() void {
    ui.app_icons.* = lookup;
}

/// VeloFiles' icon tones.
pub const Tone = enum { default, muted, primary, primary_text, destructive, folder, code, media, archive, success, warning };

pub fn toneColor(c: *const ui.Context, tone: Tone) ui.Color {
    const th = c.theme;
    const tk = theme.tokens(c);
    return switch (tone) {
        .default => th.text,
        .muted => th.muted,
        .primary => th.accentInk(),
        .primary_text => th.accent_text,
        .destructive => th.danger,
        .folder => tk.folder,
        .code => tk.code,
        .media => tk.media,
        .archive => tk.archive,
        .success => th.success,
        .warning => th.warning,
    };
}

pub const Options = struct {
    size: f32 = 16,
    tone: Tone = .default,
    /// Overrides the tone.
    color: ?ui.Color = null,
    /// A square box it is centered in.
    frame: ?f32 = null,
};

/// Draws icon `name` in a tone.
pub fn icon(c: *ui.Context, name: []const u8, opts: Options) void {
    ui.icon(c, name, .{ .size = opts.size, .frame = opts.frame, .color = opts.color orelse toneColor(c, opts.tone) });
}

/// What a file is, as `core/fs` tells (`FileKind`, same tags).
pub const Kind = enum { folder, image, code, document, archive, audio, video, executable, file };

/// `Kind` from any enum with the same tag names (core's `FileKind`).
pub fn kindOf(k: anytype) Kind {
    return std.meta.stringToEnum(Kind, @tagName(k)) orelse .file;
}

pub const FileIcon = struct { name: []const u8, tone: Tone };

/// The icon of a file kind (VeloFiles' `fileIconFor`).
pub fn forKind(k: Kind) FileIcon {
    return switch (k) {
        .folder => .{ .name = "folder", .tone = .folder },
        .image => .{ .name = "file-image", .tone = .media },
        .code => .{ .name = "file-code", .tone = .code },
        .document => .{ .name = "file-text", .tone = .default },
        .archive => .{ .name = "file-archive", .tone = .archive },
        .audio => .{ .name = "file-audio", .tone = .media },
        .video => .{ .name = "file-video", .tone = .media },
        .executable => .{ .name = "terminal", .tone = .muted },
        .file => .{ .name = "file", .tone = .muted },
    };
}

const by_ext = std.StaticStringMap(FileIcon).initComptime(.{
    .{ "json", FileIcon{ .name = "file-braces", .tone = .warning } },
    .{ "jsonc", FileIcon{ .name = "file-braces", .tone = .warning } },
    .{ "toml", FileIcon{ .name = "file-cog", .tone = .muted } },
    .{ "yaml", FileIcon{ .name = "file-cog", .tone = .muted } },
    .{ "yml", FileIcon{ .name = "file-cog", .tone = .muted } },
    .{ "ini", FileIcon{ .name = "file-cog", .tone = .muted } },
    .{ "cfg", FileIcon{ .name = "file-cog", .tone = .muted } },
    .{ "conf", FileIcon{ .name = "file-cog", .tone = .muted } },
    .{ "env", FileIcon{ .name = "file-cog", .tone = .muted } },
    .{ "sh", FileIcon{ .name = "file-terminal", .tone = .success } },
    .{ "bash", FileIcon{ .name = "file-terminal", .tone = .success } },
    .{ "zsh", FileIcon{ .name = "file-terminal", .tone = .success } },
    .{ "ps1", FileIcon{ .name = "file-terminal", .tone = .success } },
    .{ "bat", FileIcon{ .name = "file-terminal", .tone = .success } },
    .{ "cmd", FileIcon{ .name = "file-terminal", .tone = .success } },
    .{ "md", FileIcon{ .name = "book-open", .tone = .primary } },
    .{ "mdx", FileIcon{ .name = "book-open", .tone = .primary } },
    .{ "sql", FileIcon{ .name = "database", .tone = .code } },
    .{ "db", FileIcon{ .name = "database", .tone = .code } },
    .{ "sqlite", FileIcon{ .name = "database", .tone = .code } },
    .{ "sqlite3", FileIcon{ .name = "database", .tone = .code } },
    .{ "csv", FileIcon{ .name = "file-spreadsheet", .tone = .success } },
    .{ "tsv", FileIcon{ .name = "file-spreadsheet", .tone = .success } },
    .{ "xls", FileIcon{ .name = "file-spreadsheet", .tone = .success } },
    .{ "xlsx", FileIcon{ .name = "file-spreadsheet", .tone = .success } },
    .{ "diff", FileIcon{ .name = "file-diff", .tone = .warning } },
    .{ "patch", FileIcon{ .name = "file-diff", .tone = .warning } },
    .{ "ttf", FileIcon{ .name = "file-type", .tone = .media } },
    .{ "otf", FileIcon{ .name = "file-type", .tone = .media } },
    .{ "woff", FileIcon{ .name = "file-type", .tone = .media } },
    .{ "woff2", FileIcon{ .name = "file-type", .tone = .media } },
    .{ "3mf", FileIcon{ .name = "file-archive", .tone = .archive } },
    .{ "lock", FileIcon{ .name = "file-lock", .tone = .muted } },
});

/// The icon of an entry (VeloFiles' `fileIconForEntry`): by name and
/// extension first, then by kind.
pub fn forFile(name: []const u8, is_dir: bool, kind: Kind) FileIcon {
    if (is_dir) return forKind(.folder);
    var low_buf: [256]u8 = undefined;
    const n = @min(name.len, low_buf.len);
    const low = std.ascii.lowerString(low_buf[0..n], name[0..n]);
    if (std.mem.startsWith(u8, low, ".git")) return .{ .name = "git-branch", .tone = .archive };
    if (std.mem.endsWith(u8, low, "-lock.json") or std.mem.endsWith(u8, low, "-lock.yaml")) return .{ .name = "file-lock", .tone = .muted };
    if (std.mem.lastIndexOfScalar(u8, low, '.')) |at| if (at > 0) {
        if (by_ext.get(low[at + 1 ..])) |fi| return fi;
    };
    return forKind(kind);
}

/// The icon of a sidebar quick-access shortcut (`quickAccessIcon`).
pub fn forQuickAccess(id: []const u8) []const u8 {
    const m = std.StaticStringMap([]const u8).initComptime(.{
        .{ "home", "home" },         .{ "desktop", "monitor" }, .{ "downloads", "download" },
        .{ "documents", "file-text" }, .{ "pictures", "image" }, .{ "music", "music" },
        .{ "videos", "film" },
    });
    return m.get(id) orelse "folder";
}

/// Git status kinds that show a badge.
pub const GitStatus = enum { clean, modified, added, deleted, untracked, conflict, ignored };

pub fn gitColor(c: *const ui.Context, s: GitStatus) ui.Color {
    const g = theme.tokens(c).git;
    return switch (s) {
        .clean => g.clean,
        .modified, .deleted => g.modified,
        .added => g.added,
        .untracked => g.untracked,
        .conflict => g.conflict,
        .ignored => g.ignored,
    };
}

fn glyphOf(s: GitStatus) []const u8 {
    return switch (s) {
        .clean => "git.glyph.clean",
        .modified => "git.glyph.modified",
        .conflict => "git.glyph.conflict",
        .added => "git.glyph.added",
        .deleted, .ignored => "git.glyph.minus",
        .untracked => "git.glyph.untracked",
    };
}

/// The badge's side for an icon `icon_size` points (VeloFiles' metrics).
pub fn gitBadgeSize(icon_size: f32) f32 {
    if (icon_size <= 20) return 10;
    if (icon_size <= 44) return 15;
    return 18;
}

/// A git status badge, `size` points square: a halo in the surface colour,
/// the status' disc (a triangle for conflicts) and its glyph.
pub fn gitBadge(c: *ui.Context, s: GitStatus, size: f32) void {
    const tri = s == .conflict;
    _ = c.open(.{ .width = .{ .px = size }, .height = .{ .px = size } }, null);
    defer c.end();
    const layers = [_]struct { []const u8, ui.Color }{
        .{ if (tri) "git.halo.triangle" else "git.halo.circle", c.theme.surface.alpha(0.9) },
        .{ if (tri) "git.fill.triangle" else "git.fill.circle", gitColor(c, s) },
        .{ glyphOf(s), theme.tokens(c).git.badge_text },
    };
    for (layers) |l| {
        _ = c.open(.{ .absolute = true }, null);
        ui.icon(c, l[0], .{ .size = size, .color = l[1] });
        c.end();
    }
}

/// An icon with a git badge over its bottom left corner (`status` null:
/// the icon alone).
pub fn withGitBadge(c: *ui.Context, name: []const u8, opts: Options, status: ?GitStatus) void {
    const side = opts.frame orelse opts.size;
    _ = c.open(.{ .width = .{ .px = side }, .height = .{ .px = side }, .align_items = .center, .justify = .center }, null);
    defer c.end();
    icon(c, name, opts);
    const s = status orelse return;
    const b = gitBadgeSize(opts.size);
    const inset: f32 = if (opts.size > 44) 0 else -1;
    _ = c.open(.{ .absolute = true, .offset = .{ .x = inset, .y = side - b - inset } }, null);
    gitBadge(c, s, b);
    c.end();
}

/// Tag dots: `size` points each (8 in rows, 10 in menus).
pub fn tagDots(c: *ui.Context, tags: []const theme.TagColor, size: f32) void {
    if (tags.len == 0) return;
    _ = c.open(.{ .direction = .row, .gap = 4, .align_items = .center }, null);
    defer c.end();
    for (tags) |t| tagDot(c, t, size);
}

pub fn tagDot(c: *ui.Context, t: theme.TagColor, size: f32) void {
    _ = c.leaf(.{ .width = .{ .px = size }, .height = .{ .px = size }, .radius = size, .background = theme.tag_colors[@backingInt(t)] }, .none, null);
}

/// A dot of any colour (a menu item's, a legend's).
pub fn dot(c: *ui.Context, color: ui.Color, size: f32) void {
    _ = c.leaf(.{ .width = .{ .px = size }, .height = .{ .px = size }, .radius = size, .background = color }, .none, null);
}

const testing = std.testing;

test "every VeloFiles icon name resolves" {
    const velofiles = [_][]const u8{ "arrow-left", "arrow-left-right", "arrow-right", "arrow-up", "arrow-up-down", "refresh-cw", "chevron-left", "chevron-right", "chevron-down", "chevron-up", "home", "hard-drive", "monitor", "download", "file-text", "image", "music", "film", "plus", "folder-plus", "file-plus", "scissors", "copy", "clipboard-paste", "pencil", "trash-2", "search", "x", "check", "more-horizontal", "external-link", "eye", "eye-off", "list", "layout-grid", "columns-2", "columns-3", "panel-left", "panel-right", "sun", "moon", "contrast", "folder", "file", "file-code", "file-braces", "file-cog", "file-lock", "file-terminal", "file-spreadsheet", "file-diff", "file-type", "file-image", "file-audio", "file-video", "file-archive", "book-open", "database", "git-branch", "grip-vertical", "minus", "terminal", "info", "alert-circle", "pin", "pin-off", "settings", "zap", "calculator", "shield", "command", "corner-down-left", "app-window", "folder-open", "folder-input", "folder-symlink", "inbox", "link-2", "keyboard", "star", "undo-2", "redo-2", "play", "pause", "volume-2", "volume-x", "repeat", "rotate-ccw", "rotate-cw", "tag", "chart-pie", "circle-arrow-up", "cloud", "cloud-download", "loader-circle", "lock", "linux" };
    for (velofiles) |n| {
        const svg = lookup(n) orelse return error.MissingIcon;
        try testing.expect(std.mem.indexOf(u8, svg, "<svg") != null);
    }
    try testing.expect(lookup("chevron.down") == null);
}

test "file icons by name, extension and kind" {
    try testing.expectEqualStrings("folder", forFile("src", true, .folder).name);
    try testing.expectEqual(Tone.folder, forFile("src", true, .file).tone);
    try testing.expectEqualStrings("file-braces", forFile("package.json", false, .code).name);
    try testing.expectEqualStrings("file-lock", forFile("pnpm-lock.yaml", false, .file).name);
    try testing.expectEqualStrings("file-lock", forFile("Cargo.LOCK", false, .file).name);
    try testing.expectEqualStrings("git-branch", forFile(".gitignore", false, .file).name);
    try testing.expectEqualStrings("book-open", forFile("README.md", false, .document).name);
    try testing.expectEqualStrings("file-code", forFile("main.zig", false, .code).name);
    try testing.expectEqualStrings("file-video", forFile("a.mp4", false, .video).name);
    try testing.expectEqualStrings("terminal", forFile("a.exe", false, .executable).name);
    try testing.expectEqualStrings("file", forFile(".hidden", false, .file).name);
    const Fs = enum { folder, image, code, document, archive, audio, video, executable, file };
    try testing.expectEqual(Kind.archive, kindOf(Fs.archive));
    try testing.expectEqualStrings("download", forQuickAccess("downloads"));
    try testing.expectEqualStrings("folder", forQuickAccess("custom"));
    try testing.expectEqual(@as(f32, 10), gitBadgeSize(15));
    try testing.expectEqual(@as(f32, 18), gitBadgeSize(72));
}

test "icons, badges and dots draw" {
    install();
    const S = struct {
        fn view(_: *@This(), c: *ui.Context) void {
            ui.row(c, .{ .gap = 8, .padding = .all(8), .align_items = .center });
            defer ui.end(c);
            icon(c, "linux", .{ .size = 24 });
            withGitBadge(c, "folder", .{ .size = 32, .tone = .folder }, .modified);
            withGitBadge(c, "file-code", .{ .size = 16, .tone = .code }, .conflict);
            tagDots(c, &.{ .red, .blue, .purple }, 8);
            ui.text(c, "icons", .{});
        }
    };
    var s: S = .{};
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&s, S.view), .{ .width = 240, .height = 60 });
    defer t.deinit();
    try testing.expect(t.hasText("icons"));
    var icons_drawn: usize = 0;
    for (t.ctx.nodes.items) |n| switch (n.content) {
        .icon => icons_drawn += 1,
        else => {},
    };
    try testing.expectEqual(@as(usize, 9), icons_drawn);
}
