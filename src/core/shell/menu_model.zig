//! Shell context menu rows, the pure part (VeloFiles' context_menu.rs):
//! Win32 labels, hidden built-in verbs, stable pin keys, separator
//! clean-up, packaged rows, and deep copies out of a call's arena.
const std = @import("std");
const types = @import("types.zig");
const packaged_win = @import("packaged_win.zig");

const Allocator = std.mem.Allocator;
const Item = types.ShellMenuItem;

/// Packaged commands' ids start here (classic ones are 1..0x7FFF).
pub const pkg_cmd_base: u32 = 0x10000;

pub const Label = struct { label: []const u8, shortcut: ?[]const u8 };

/// `"&Open\tCtrl+O"` → "Open" + "Ctrl+O"; `"7-Zip(&Z)"` → "7-Zip(Z)";
/// "&&" stays one "&".
pub fn parseWin32Label(a: Allocator, raw: []const u8) !Label {
    var text = raw;
    var hint: ?[]const u8 = null;
    if (std.mem.indexOfScalar(u8, raw, '\t')) |tab| {
        text = raw[0..tab];
        const h = std.mem.trim(u8, raw[tab + 1 ..], " \t\r\n");
        if (h.len > 0) hint = try a.dupe(u8, h);
    }
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] == '&') {
            if (i + 1 < text.len and text[i + 1] == '&') {
                try out.append(a, '&');
                i += 1;
            }
            continue;
        }
        try out.append(a, text[i]);
    }
    return .{ .label = std.mem.trim(u8, out.items, " \t\r\n"), .shortcut = hint };
}

/// Explorer verbs our own menu already offers.
pub const hidden_verbs = [_][]const u8{
    "open",                     "explore",                 "opennewwindow",         "opennewprocess",
    "openas",                   "cut",                     "copy",                  "paste",
    "pastelink",                "delete",                  "rename",                "properties",
    "link",                     "copyaspath",              "pintohome",             "unpinfromhome",
    "runas",                    "setdesktopwallpaper",     "find",                  "windows.openinnewtab",
    "windows.openinnewprocess", "windows.openinnewwindow", "windows.cut",           "windows.copy",
    "windows.paste",            "windows.delete",          "windows.rename",        "windows.properties",
    "windows.copyaspath",       "windows.pintohome",       "windows.unpinfromhome", "windows.navpane",
};

pub fn isHiddenVerb(verb: []const u8) bool {
    if (verb.len == 0) return false;
    for (hidden_verbs) |v| if (std.ascii.eqlIgnoreCase(v, verb)) return true;
    return false;
}

/// `<source>:<verb>` (lowercase) or `label:<label>` (trimmed, lowercase).
pub fn makeStableKey(a: Allocator, source: []const u8, verb: []const u8, label: []const u8) ![]const u8 {
    if (verb.len > 0) return a.print("{s}:{s}", .{ source, try std.ascii.allocLowerString(a, verb) });
    return a.print("label:{s}", .{try std.ascii.allocLowerString(a, std.mem.trim(u8, label, " \t\r\n"))});
}

/// Drops leading, trailing and repeated separators, at every level.
pub fn normalizeSeparators(a: Allocator, items: []const Item) ![]Item {
    var out: std.ArrayList(Item) = .empty;
    for (items) |item| {
        var it = item;
        if (it.children.len > 0) it.children = try normalizeSeparators(a, it.children);
        if (it.separator and (out.items.len == 0 or out.items[out.items.len - 1].separator)) continue;
        try out.append(a, it);
    }
    while (out.items.len > 0 and out.items[out.items.len - 1].separator) out.items.len -= 1;
    return out.items;
}

pub fn separator(source: types.MenuSource) Item {
    return .{ .separator = true, .source = source };
}

/// A packaged command as a row (a submenu has id 0).
pub fn convertPackaged(a: Allocator, p: packaged_win.Shown) !Item {
    const children = try a.alloc(Item, p.children.len);
    for (p.children, children) |c, *o| o.* = try convertPackaged(a, c);
    const key = try a.print("pkg:{s}", .{p.clsid});
    return .{
        .key = key,
        .id = if (p.children.len > 0) 0 else pkg_cmd_base + @as(u32, @intCast(p.idx)),
        .label = p.label,
        .verb = key,
        .icon = p.icon,
        .enabled = p.enabled,
        .source = .packaged,
        .children = children,
    };
}

/// The folder commands run in: the folder itself for a background menu,
/// else the first item's parent (or the item).
pub fn workingDir(paths: []const []const u8, background: bool) ?[]const u8 {
    if (paths.len == 0) return null;
    if (background) return paths[0];
    return std.fs.path.dirnameWindows(paths[0]) orelse paths[0];
}

/// A deep copy of rows (labels, icons, children) into `a`.
pub fn dupeItems(a: Allocator, items: []const Item) ![]Item {
    const out = try a.alloc(Item, items.len);
    for (items, out) |it, *o| {
        o.* = it;
        o.key = try a.dupe(u8, it.key);
        o.label = try a.dupe(u8, it.label);
        o.verb = try a.dupe(u8, it.verb);
        o.shortcut = if (it.shortcut) |s| try a.dupe(u8, s) else null;
        o.icon = if (it.icon) |img| .{ .width = img.width, .height = img.height, .rgba = try a.dupe(u8, img.rgba) } else null;
        o.children = try dupeItems(a, it.children);
    }
    return out;
}

test "win32 labels lose mnemonics and keep hints" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const l1 = try parseWin32Label(a, "&Open");
    try std.testing.expectEqualStrings("Open", l1.label);
    try std.testing.expect(l1.shortcut == null);
    const l2 = try parseWin32Label(a, "Save && &Close\tCtrl+S");
    try std.testing.expectEqualStrings("Save & Close", l2.label);
    try std.testing.expectEqualStrings("Ctrl+S", l2.shortcut.?);
    try std.testing.expectEqualStrings("7-Zip(Z)", (try parseWin32Label(a, "7-Zip(&Z)")).label);
}

test "hidden verbs, keys and separators" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expect(isHiddenVerb("Copy"));
    try std.testing.expect(isHiddenVerb("Windows.Delete"));
    try std.testing.expect(!isHiddenVerb("7-Zip"));
    try std.testing.expect(!isHiddenVerb(""));
    try std.testing.expectEqualStrings("verb:opencmd", try makeStableKey(a, "verb", "OpenCmd", "x"));
    try std.testing.expectEqualStrings("label:git bash", try makeStableKey(a, "verb", "", " Git Bash "));
    const sep = separator(.classic);
    const row = struct {
        fn f(id: u32, label: []const u8) Item {
            return .{ .id = id, .label = label, .enabled = true };
        }
    }.f;
    const sub = [_]Item{ sep, row(5, "inner"), sep };
    var withsub = row(0, "Sub");
    withsub.children = &sub;
    const list = [_]Item{ sep, row(1, "A"), sep, sep, row(2, "B"), withsub, sep };
    const got = try normalizeSeparators(a, &list);
    try std.testing.expectEqual(@as(usize, 4), got.len);
    try std.testing.expectEqualStrings("A", got[0].label);
    try std.testing.expect(got[1].separator);
    try std.testing.expectEqualStrings("B", got[2].label);
    try std.testing.expectEqual(@as(usize, 1), got[3].children.len);
    const copy = try dupeItems(a, got);
    try std.testing.expectEqualStrings("inner", copy[3].children[0].label);
    try std.testing.expectEqualStrings("C:\\dir", workingDir(&.{"C:\\dir\\a.txt"}, false).?);
    try std.testing.expectEqualStrings("C:\\dir", workingDir(&.{"C:\\dir"}, true).?);
    const shown: packaged_win.Shown = .{ .idx = 3, .clsid = "abc", .label = "Edit", .icon = null, .enabled = true, .children = &.{} };
    const p = try convertPackaged(a, shown);
    try std.testing.expectEqual(pkg_cmd_base + 3, p.id);
    try std.testing.expectEqualStrings("pkg:abc", p.key);
    try std.testing.expectEqual(types.MenuSource.packaged, p.source);
}
