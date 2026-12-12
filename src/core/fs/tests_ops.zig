//! Tests: listing, stat, create/rename/write/delete, copy/move with policies.
const std = @import("std");
const builtin = @import("builtin");
const fs = @import("fs.zig");
const win = @import("win.zig");
const u = @import("testutil.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectError = std.testing.expectError;

fn find(entries: []const fs.FileEntry, name: []const u8) ?fs.FileEntry {
    for (entries) |e| if (std.mem.eql(u8, e.name, name)) return e;
    return null;
}

test "listDir lists entries with kinds, sizes and hidden rules" {
    var t = try u.Tmp.init();
    defer t.deinit();
    try t.write("photo.PNG", "12345");
    try t.write("main.rs", "fn main() {}");
    try t.write(".secret", "s");
    try t.write("Makefile", "");
    try t.mkdir("folder.zip");

    var shown = try fs.listDir(u.gpa, u.io, t.root, false);
    defer shown.deinit();
    try expectEqual(@as(usize, 4), shown.entries.len);
    try expect(find(shown.entries, ".secret") == null);
    const photo = find(shown.entries, "photo.PNG").?;
    try expectEqual(fs.FileKind.image, photo.kind);
    try expectEqualStrings("png", photo.extension);
    try expectEqual(@as(u64, 5), photo.size);
    try expect(photo.modified_ms > 0);
    try expectEqualStrings(t.path("photo.PNG"), photo.path);
    try expectEqual(fs.FileKind.code, find(shown.entries, "main.rs").?.kind);
    try expectEqual(fs.FileKind.file, find(shown.entries, "Makefile").?.kind);
    const folder = find(shown.entries, "folder.zip").?;
    try expect(folder.is_dir);
    try expectEqual(fs.FileKind.folder, folder.kind);
    try expectEqualStrings("", folder.extension);
    try expectEqual(@as(u64, 0), folder.size);

    var all = try fs.listDir(u.gpa, u.io, t.root, true);
    defer all.deinit();
    try expectEqual(@as(usize, 5), all.entries.len);
    try expect(find(all.entries, ".secret").?.is_hidden);
    try expect(!find(all.entries, "main.rs").?.is_hidden);
}

test "listDir reports a missing folder and normalizes its path" {
    var t = try u.Tmp.init();
    defer t.deinit();
    try std.testing.expect(std.meta.isError(fs.listDir(u.gpa, u.io, t.path("nope"), true)));
    const with_sep = try std.mem.concat(t.a(), u8, &.{ t.root, &.{std.fs.path.sep} });
    var l = try fs.listDir(u.gpa, u.io, with_sep, true);
    defer l.deinit();
    try expectEqualStrings(t.root, l.path);
}

test "listDir hides protected OS files even with hidden shown (Windows)" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var t = try u.Tmp.init();
    defer t.deinit();
    try t.write("desktop.ini", "x");
    try t.write("hidden.txt", "x");
    try expect(win.setAttributes(u.gpa, t.path("desktop.ini"), 0x2 | 0x4));
    try expect(win.setAttributes(u.gpa, t.path("hidden.txt"), 0x2));
    var l = try fs.listDir(u.gpa, u.io, t.root, true);
    defer l.deinit();
    try expect(find(l.entries, "desktop.ini") == null);
    try expect(find(l.entries, "hidden.txt").?.is_hidden);
    var l2 = try fs.listDir(u.gpa, u.io, t.root, false);
    defer l2.deinit();
    try expectEqual(@as(usize, 0), l2.entries.len);
}

test "statEntries skips missing paths" {
    var t = try u.Tmp.init();
    defer t.deinit();
    try t.write("a.md", "hello");
    try t.mkdir("dir");
    const got = try fs.statEntries(t.a(), u.io, &.{ t.path("a.md"), t.path("missing"), t.path("dir") });
    try expectEqual(@as(usize, 2), got.len);
    try expectEqualStrings("a.md", got[0].name);
    try expectEqual(fs.FileKind.document, got[0].kind);
    try expectEqual(@as(u64, 5), got[0].size);
    try expect(got[1].is_dir);
    try expectEqualStrings(t.path("dir"), got[1].path);
}

test "create, write, rename, copy, move, move exact and delete" {
    var t = try u.Tmp.init();
    defer t.deinit();
    const sub = try fs.createDir(u.gpa, u.io, t.root, " docs ");
    defer u.gpa.free(sub);
    try expectEqualStrings(t.path("docs"), sub);
    try expect(fs.isDir(u.io, sub));
    try expectError(error.AlreadyExists, fs.createDir(u.gpa, u.io, t.root, "docs"));
    try expectError(error.NameEmpty, fs.createDir(u.gpa, u.io, t.root, "  "));

    const file = try fs.createFile(u.gpa, u.io, t.root, "notes.md");
    defer u.gpa.free(file);
    try fs.writeTextFile(u.io, file, "hello explorer");
    try expectError(error.AlreadyExists, fs.createFile(u.gpa, u.io, t.root, "notes.md"));

    const renamed = try fs.renameEntry(u.gpa, u.io, file, "readme.md");
    defer u.gpa.free(renamed);
    try expectEqualStrings("hello explorer", try t.read("readme.md"));
    try expectError(error.AlreadyExists, fs.renameEntry(u.gpa, u.io, renamed, "docs"));
    const same = try fs.renameEntry(u.gpa, u.io, renamed, "readme.md");
    u.gpa.free(same);

    const c1 = try fs.copyEntries(t.a(), u.gpa, u.io, &.{renamed}, sub);
    try expectEqual(@as(usize, 1), c1.len);
    try expect(t.exists("docs/readme.md"));
    const c2 = try fs.copyEntries(t.a(), u.gpa, u.io, &.{ renamed, t.path("missing") }, sub);
    try expectEqual(@as(usize, 1), c2.len);
    try expectEqualStrings(t.path("docs/readme - Copy.md"), c2[0].to);

    try expectError(error.DestinationNotDirectory, fs.moveEntries(t.a(), u.gpa, u.io, &.{renamed}, t.path("docs/readme.md")));
    const m = try fs.moveEntries(t.a(), u.gpa, u.io, &.{renamed}, sub);
    try expectEqual(@as(usize, 1), m.len);
    try expectEqualStrings(t.path("docs/readme - Copy (2).md"), m[0].to);
    try expect(!t.exists("readme.md"));

    // Exact moves for undo/redo.
    const target = t.path("exact.md");
    try fs.moveExact(u.gpa, u.io, m[0].to, target);
    try expect(t.exists("exact.md"));
    try expect(!t.exists("docs/readme - Copy (2).md"));
    try expectError(error.SourceMissing, fs.moveExact(u.gpa, u.io, m[0].to, target));
    try expectError(error.DestinationExists, fs.moveExact(u.gpa, u.io, target, t.path("docs/readme.md")));
    try expectError(error.DestinationParentMissing, fs.moveExact(u.gpa, u.io, target, t.path("nowhere/x.md")));

    const removed = try fs.deleteEntries(u.io, &.{ sub, target, t.path("missing") }, null);
    try expectEqual(@as(u32, 2), removed);
    try expect(!t.exists("docs"));
    try expect(!t.exists("exact.md"));
}

test "transferEntries reports the completed prefix and resolved names" {
    for ([_]fs.TransferKind{ .copy, .move }) |kind| {
        var t = try u.Tmp.init();
        defer t.deinit();
        try t.mkdir("destination");
        try t.write("first.txt", "first");
        try t.write("last.txt", "last");
        try t.write("destination/first.txt", "existing");
        const sources = [_][]const u8{ t.path("first.txt"), t.path("missing"), t.path("last.txt") };
        const r = try fs.transferEntries(t.a(), u.gpa, u.io, &sources, t.path("destination"), kind);
        try expect(std.mem.indexOf(u8, r.error_message.?, "missing") != null);
        try expectEqual(@as(usize, 1), r.completed.len);
        try expectEqualStrings(sources[0], r.completed[0].from);
        try expectEqualStrings(t.path("destination/first - Copy.txt"), r.completed[0].to);
        try expectEqualStrings("first", try t.read("destination/first - Copy.txt"));
        try expectEqualStrings("existing", try t.read("destination/first.txt"));
        try expectEqual(kind == .copy, t.exists("first.txt"));
        try expect(t.exists("last.txt"));
        try expect(!t.exists("destination/last.txt"));
    }
}

test "transferEntryWithPolicy: skip, keep both, overwrite files and folders" {
    for ([_]fs.TransferKind{ .copy, .move }) |kind| {
        var t = try u.Tmp.init();
        defer t.deinit();
        try t.mkdir("src");
        try t.mkdir("dst");
        const dst = t.path("dst");
        const a = t.a();

        try t.write("src/skip.txt", "incoming");
        try t.write("dst/skip.txt", "existing");
        try expect((try fs.transferEntryWithPolicy(a, u.gpa, u.io, t.path("src/skip.txt"), dst, kind, .skip)) == null);
        try expectEqualStrings("existing", try t.read("dst/skip.txt"));
        try expect(t.exists("src/skip.txt"));

        try t.write("src/keep.txt", "incoming-keep");
        try t.write("dst/keep.txt", "existing-keep");
        const kept = (try fs.transferEntryWithPolicy(a, u.gpa, u.io, t.path("src/keep.txt"), dst, kind, .keep_both)).?;
        try expectEqualStrings(t.path("dst/keep - Copy.txt"), kept.to);
        try expectEqualStrings("existing-keep", try t.read("dst/keep.txt"));
        try expectEqualStrings("incoming-keep", try t.read("dst/keep - Copy.txt"));
        try expectEqual(kind == .copy, t.exists("src/keep.txt"));

        try t.write("src/replace.txt", "new-content");
        try t.write("dst/replace.txt", "old-content");
        const replaced = (try fs.transferEntryWithPolicy(a, u.gpa, u.io, t.path("src/replace.txt"), dst, kind, .overwrite)).?;
        try expectEqualStrings(t.path("dst/replace.txt"), replaced.to);
        try expectEqualStrings("new-content", try t.read("dst/replace.txt"));
        try expectEqual(kind == .copy, t.exists("src/replace.txt"));

        try t.write("src/bundle/fresh.txt", "1");
        try t.write("dst/bundle/stale.txt", "0");
        _ = (try fs.transferEntryWithPolicy(a, u.gpa, u.io, t.path("src/bundle"), dst, kind, .overwrite)).?;
        try expect(t.exists("dst/bundle/fresh.txt"));
        try expect(!t.exists("dst/bundle/stale.txt"));

        var l = try fs.listDir(u.gpa, u.io, dst, true);
        defer l.deinit();
        for (l.entries) |e| try expect(!std.mem.startsWith(u8, e.name, ".velofiles_replace_tmp_"));

        try expectError(error.DestinationNotDirectory, fs.transferEntryWithPolicy(a, u.gpa, u.io, t.path("dst/keep.txt"), t.path("dst/keep.txt"), kind, .skip));
    }
}

test "folders never go into themselves and never overwrite themselves" {
    var t = try u.Tmp.init();
    defer t.deinit();
    try t.write("box/inner/f.txt", "x");
    const a = t.a();
    try expectError(error.IntoItself, fs.transferEntryWithPolicy(a, u.gpa, u.io, t.path("box"), t.path("box/inner"), .copy, .keep_both));
    try expectError(error.IntoItself, fs.transferEntryWithPolicy(a, u.gpa, u.io, t.path("box"), t.path("box"), .move, .keep_both));
    try expectError(error.OverwriteSelf, fs.transferEntryWithPolicy(a, u.gpa, u.io, t.path("box/inner/f.txt"), t.path("box/inner"), .copy, .overwrite));
    // Keep both into the same folder makes a copy beside it.
    const pair = (try fs.transferEntryWithPolicy(a, u.gpa, u.io, t.path("box/inner/f.txt"), t.path("box/inner"), .copy, .keep_both)).?;
    try expectEqualStrings(t.path("box/inner/f - Copy.txt"), pair.to);
}

test "nested folder copies keep their tree and contents" {
    var t = try u.Tmp.init();
    defer t.deinit();
    try t.write("tree/a.txt", "A");
    try t.write("tree/sub/b.txt", "BB");
    try t.mkdir("tree/empty");
    try t.mkdir("out");
    const pairs = try fs.copyEntries(t.a(), u.gpa, u.io, &.{t.path("tree")}, t.path("out"));
    try expectEqual(@as(usize, 1), pairs.len);
    try expectEqualStrings("A", try t.read("out/tree/a.txt"));
    try expectEqualStrings("BB", try t.read("out/tree/sub/b.txt"));
    try expect(fs.isDir(u.io, t.path("out/tree/empty")));
}
