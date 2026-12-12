//! Windows 11 packaged context-menu verbs, the pure part (VeloFiles'
//! packaged_verbs.rs): `windows.fileExplorerContextMenus` in an
//! AppxManifest.xml, package family/version, which verbs apply to a
//! selection, and icon-spec parsing. packaged_win.zig does the COM.
const std = @import("std");
const com = @import("../../platform/win32/com.zig");

const Allocator = std.mem.Allocator;

/// One verb an installed package declares.
pub const DeclaredVerb = struct {
    /// Lowercase, no braces.
    clsid: []const u8,
    types: std.ArrayList([]const u8) = .empty,
    package_full: []const u8 = "",
    package_root: []const u8 = "",
};

/// The value of attribute `name` in a tag's text (needs whitespace before).
pub fn attr(tag: []const u8, name: []const u8) ?[]const u8 {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, tag, from, name)) |i| {
        const after = tag[i + name.len ..];
        from = i + name.len;
        if (i == 0 or !std.ascii.isWhitespace(tag[i - 1])) continue;
        const t = std.mem.trimStart(u8, after, " \t\r\n");
        if (t.len == 0 or t[0] != '=') continue;
        const v = std.mem.trimStart(u8, t[1..], " \t\r\n");
        if (v.len == 0 or (v[0] != '"' and v[0] != '\'')) continue;
        const end = std.mem.indexOfScalar(u8, v[1..], v[0]) orelse return null;
        return v[1 .. 1 + end];
    }
    return null;
}

const TagName = struct { name: []const u8, closing: bool };

fn tagName(tag: []const u8) TagName {
    const closing = tag.len > 0 and tag[0] == '/';
    const t = std.mem.trimStart(u8, tag, "/");
    var end: usize = 0;
    while (end < t.len and !std.ascii.isWhitespace(t[end]) and t[end] != '/' and t[end] != '>') end += 1;
    const full = t[0..end];
    const colon = std.mem.lastIndexOfScalar(u8, full, ':');
    return .{ .name = if (colon) |c| full[c + 1 ..] else full, .closing = closing };
}

/// `{ABC-...}` / `abc-...` → `abc-...` (36 chars) or null.
pub fn normalizeClsid(a: Allocator, raw: []const u8) !?[]const u8 {
    const t = std.mem.trim(u8, std.mem.trim(u8, raw, " \t\r\n"), "{}");
    if (t.len != 36) return null;
    return try std.ascii.allocLowerString(a, t);
}

/// The context-menu verbs a manifest declares, merged by CLSID.
pub fn parseManifest(a: Allocator, xml: []const u8) ![]DeclaredVerb {
    var out: std.ArrayList(DeclaredVerb) = .empty;
    var in_menus = false;
    var item_type: ?[]const u8 = null;
    var rest = xml;
    while (std.mem.indexOfScalar(u8, rest, '<')) |start| {
        const len = std.mem.indexOfScalar(u8, rest[start..], '>') orelse break;
        const tag = rest[start + 1 .. start + len];
        rest = rest[start + len + 1 ..];
        const tn = tagName(tag);
        if (std.mem.eql(u8, tn.name, "Extension")) {
            if (tn.closing) {
                in_menus = false;
                item_type = null;
            } else if (attr(tag, "Category")) |c| {
                if (std.mem.eql(u8, c, "windows.fileExplorerContextMenus")) in_menus = true;
            }
        } else if (std.mem.eql(u8, tn.name, "ItemType")) {
            if (tn.closing) item_type = null else if (in_menus) item_type = attr(tag, "Type");
        } else if (std.mem.eql(u8, tn.name, "Verb") and !tn.closing and in_menus) {
            const t = item_type orelse continue;
            const id = (try normalizeClsid(a, attr(tag, "Clsid") orelse continue)) orelse continue;
            const existing = for (out.items) |*d| {
                if (std.mem.eql(u8, d.clsid, id)) break d;
            } else null;
            if (existing) |d| {
                for (d.types.items) |x| {
                    if (std.ascii.eqlIgnoreCase(x, t)) break;
                } else try d.types.append(a, t);
            } else {
                var d: DeclaredVerb = .{ .clsid = id };
                try d.types.append(a, t);
                try out.append(a, d);
            }
        }
    }
    return out.items;
}

pub const Family = struct { family: []const u8, version: [4]u32 };

/// `Name_1.2.3.4_x64__publisher` → family `Name_publisher`, version.
pub fn familyAndVersion(a: Allocator, full: []const u8) !?Family {
    // Split from the right into 5 parts: name, version, arch, resource, publisher.
    var parts: [5][]const u8 = undefined;
    var end = full.len;
    var i: usize = 0;
    while (i < 4) : (i += 1) {
        const u = std.mem.lastIndexOfScalar(u8, full[0..end], '_') orelse return null;
        parts[4 - i] = full[u + 1 .. end];
        end = u;
    }
    parts[0] = full[0..end];
    const name = parts[0];
    const version_str = parts[1];
    const publisher = parts[4];
    if (name.len == 0 or publisher.len == 0 or version_str.len == 0) return null;
    var version: [4]u32 = @splat(0);
    var it = std.mem.splitScalar(u8, version_str, '.');
    var k: usize = 0;
    while (it.next()) |n| : (k += 1) {
        if (k < 4) version[k] = std.fmt.parseInt(u32, n, 10) catch 0;
    }
    return .{ .family = try a.print("{s}_{s}", .{ name, publisher }), .version = version };
}

/// The highest version of each package family.
pub fn newestOfEach(a: Allocator, full_names: []const []const u8) ![]const []const u8 {
    const Best = struct { family: []const u8, version: [4]u32, full: []const u8 };
    var best: std.ArrayList(Best) = .empty;
    for (full_names) |f| {
        const fv = (try familyAndVersion(a, f)) orelse continue;
        for (best.items) |*b| {
            if (std.mem.eql(u8, b.family, fv.family)) {
                if (std.mem.order(u32, &fv.version, &b.version) == .gt) b.* = .{ .family = fv.family, .version = fv.version, .full = f };
                break;
            }
        } else try best.append(a, .{ .family = fv.family, .version = fv.version, .full = f });
    }
    const out = try a.alloc([]const u8, best.items.len);
    for (best.items, out) |b, *o| o.* = b.full;
    return out;
}

/// What a selected item is, for `applies`.
pub const ItemKind = enum { root, dir, file };

pub fn kindOf(path: []const u8, is_dir: bool) ItemKind {
    if (std.fs.path.dirnameWindows(path) == null) return .root;
    return if (is_dir) .dir else .file;
}

/// Whether a verb declared for `types` applies to the selection.
pub fn applies(types: []const []const u8, items: []const []const u8, kinds: []const ItemKind, background: bool) bool {
    const H = struct {
        fn has(ts: []const []const u8, t: []const u8) bool {
            for (ts) |x| if (std.ascii.eqlIgnoreCase(x, t)) return true;
            return false;
        }
    };
    if (background) return H.has(types, "Directory\\Background");
    if (items.len == 0) return false;
    for (items, kinds) |p, k| {
        const ok = switch (k) {
            .root => H.has(types, "Drive") or H.has(types, "Directory") or H.has(types, "AllFilesystemObjects"),
            .dir => H.has(types, "Directory") or H.has(types, "Folder") or H.has(types, "AllFilesystemObjects"),
            .file => blk: {
                if (H.has(types, "*") or H.has(types, "AllFilesystemObjects")) break :blk true;
                const ext = std.fs.path.extension(std.fs.path.basenameWindows(p));
                break :blk ext.len > 1 and H.has(types, ext);
            },
        };
        if (!ok) return false;
    }
    return true;
}

/// A GUID from `xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx` (braces optional).
pub fn parseGuid(s: []const u8) ?com.GUID {
    const c = std.mem.trim(u8, std.mem.trim(u8, s, " \t\r\n"), "{}");
    if (c.len != 36 or c[8] != '-' or c[13] != '-' or c[18] != '-' or c[23] != '-') return null;
    var g: com.GUID = undefined;
    g.a = std.fmt.parseInt(u32, c[0..8], 16) catch return null;
    g.b = std.fmt.parseInt(u16, c[9..13], 16) catch return null;
    g.c = std.fmt.parseInt(u16, c[14..18], 16) catch return null;
    var tail: [16]u8 = undefined;
    @memcpy(tail[0..4], c[19..23]);
    @memcpy(tail[4..16], c[24..36]);
    for (&g.d, 0..) |*b, i| b.* = std.fmt.parseInt(u8, tail[i * 2 .. i * 2 + 2], 16) catch return null;
    return g;
}

pub const IconSpec = struct { path: []const u8, index: ?i32 };

/// `@"C:\x.dll",-12` → path and index (after indirect-string resolution).
pub fn splitIconSpec(resolved: []const u8) IconSpec {
    const s = std.mem.trim(u8, std.mem.trimStart(u8, std.mem.trim(u8, resolved, " \t"), "@"), " \t");
    if (std.mem.lastIndexOfScalar(u8, s, ',')) |i| {
        if (std.fmt.parseInt(i32, std.mem.trim(u8, s[i + 1 ..], " \t"), 10)) |idx| {
            return .{ .path = std.mem.trim(u8, std.mem.trim(u8, s[0..i], " \t"), "\""), .index = idx };
        } else |_| {}
    }
    return .{ .path = std.mem.trim(u8, s, "\""), .index = null };
}

/// How good an MRT variant name is (lower is better).
pub fn mrtRank(name_any_case: []const u8) u32 {
    var buf: [260]u8 = undefined;
    if (name_any_case.len > buf.len) return 1000;
    const n = std.ascii.lowerString(&buf, name_any_case);
    const has = struct {
        fn f(h: []const u8, x: []const u8) bool {
            return std.mem.indexOf(u8, h, x) != null;
        }
    }.f;
    const contrast: u32 = if (has(n, "contrast")) 100 else 0;
    const target: u32 = if (has(n, "targetsize-32") or has(n, "targetsize-24")) 0 else if (has(n, "scale-200") or has(n, "scale-150")) 1 else if (has(n, "scale-100")) 2 else 5;
    return contrast + target;
}

test "manifest verbs merge by clsid" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const xml =
        \\<Package><Applications><Application Id="App"><Extensions>
        \\<desktop4:Extension Category="windows.fileExplorerContextMenus">
        \\<desktop4:FileExplorerContextMenus>
        \\<desktop5:ItemType Type="*"><desktop5:Verb Id="EditWithNpp" Clsid="{B298D29A-A6ED-11DE-BA8C-A68E55D89593}" /></desktop5:ItemType>
        \\<desktop5:ItemType Type="Directory\Background"><desktop5:Verb Id="OpenHere" Clsid="9f156763-7844-4dc4-b2b1-901f640f5155" /></desktop5:ItemType>
        \\<desktop5:ItemType Type="Directory"><desktop5:Verb Id="EditWithNppDir" Clsid="{B298D29A-A6ED-11DE-BA8C-A68E55D89593}" /></desktop5:ItemType>
        \\</desktop4:FileExplorerContextMenus></desktop4:Extension></Extensions></Application></Applications></Package>
    ;
    const parsed = try parseManifest(a, xml);
    try std.testing.expectEqual(@as(usize, 2), parsed.len);
    try std.testing.expectEqualStrings("b298d29a-a6ed-11de-ba8c-a68e55d89593", parsed[0].clsid);
    try std.testing.expectEqual(@as(usize, 2), parsed[0].types.items.len);
    try std.testing.expectEqualStrings("*", parsed[0].types.items[0]);
    try std.testing.expectEqualStrings("Directory", parsed[0].types.items[1]);
    try std.testing.expectEqualStrings("Directory\\Background", parsed[1].types.items[0]);
}

test "newest package per family, names with underscores" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const kept = try newestOfEach(a, &.{ "NanaZip_3.1.1080.0_x64__gnj4mf6z9tkrc", "NanaZip_5.0.1263.0_x64__gnj4mf6z9tkrc", "NanaZip_4.0.100.0_x64__gnj4mf6z9tkrc", "NotepadPlusPlus_8.7.0.0_x64__abc123", "bogus" });
    try std.testing.expectEqual(@as(usize, 2), kept.len);
    try std.testing.expectEqualStrings("NanaZip_5.0.1263.0_x64__gnj4mf6z9tkrc", kept[0]);
    try std.testing.expectEqualStrings("NotepadPlusPlus_8.7.0.0_x64__abc123", kept[1]);
    const fv = (try familyAndVersion(a, "My_Cool_App_2.3.4.5_x64__abc123")).?;
    try std.testing.expectEqualStrings("My_Cool_App_abc123", fv.family);
    try std.testing.expectEqual([4]u32{ 2, 3, 4, 5 }, fv.version);
}

test "verbs apply to files, folders and backgrounds" {
    const dir_types: []const []const u8 = &.{ "Directory", "Directory\\Background" };
    const star: []const []const u8 = &.{"*"};
    const txt: []const []const u8 = &.{".txt"};
    try std.testing.expect(applies(dir_types, &.{"C:\\"}, &.{.root}, true));
    try std.testing.expect(!applies(star, &.{"C:\\"}, &.{.root}, true));
    try std.testing.expect(applies(star, &.{"a.txt"}, &.{.file}, false));
    try std.testing.expect(applies(txt, &.{"a.TXT"}, &.{.file}, false));
    try std.testing.expect(!applies(txt, &.{"a.png"}, &.{.file}, false));
    try std.testing.expect(applies(dir_types, &.{"C:\\"}, &.{.root}, false));
    try std.testing.expectEqual(ItemKind.root, kindOf("C:\\", true));
    try std.testing.expectEqual(ItemKind.dir, kindOf("C:\\x", true));
}

test "guids, icon specs and MRT ranks" {
    const g = parseGuid("{B298D29A-A6ED-11DE-BA8C-A68E55D89593}").?;
    try std.testing.expect(g.eql(com.GUID.parse("B298D29A-A6ED-11DE-BA8C-A68E55D89593")));
    try std.testing.expect(parseGuid("nope") == null);
    const s = splitIconSpec("@\"C:\\x\\a.dll\",-12");
    try std.testing.expectEqualStrings("C:\\x\\a.dll", s.path);
    try std.testing.expectEqual(@as(?i32, -12), s.index);
    try std.testing.expectEqual(@as(?i32, null), splitIconSpec("Assets\\a.png").index);
    try std.testing.expect(mrtRank("a.targetsize-32.png") < mrtRank("a.scale-100.png"));
    try std.testing.expect(mrtRank("a.scale-100.png") < mrtRank("a.contrast-black.targetsize-32.png"));
    try std.testing.expectEqualStrings("{a}", attr("<x Clsid=\"{a}\"/>", "Clsid").?);
    try std.testing.expect(attr("<xClsid=\"a\"/>", "Clsid") == null);
}
