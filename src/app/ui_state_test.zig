//! Tests of ui_state.zig.
const std = @import("std");
const t = std.testing;
const ui = @import("ui_state.zig");
const str = @import("strings.zig");

test "dialogs copy their data; new entry dialogs need a folder" {
    var u = ui.WindowUi.init(t.allocator);
    defer u.deinit();
    try u.openNewEntryDialog("home://", true);
    try t.expect(u.dialog == null);
    try u.openNewEntryDialog("C:\\a", false);
    try t.expect(u.dialog.? == .new_file);
    var name = [_]u8{ 'a', '.', 'z', 'i', 'p' };
    try u.openDialog(.{ .compress = .{ .paths = &.{"C:\\a\\x"}, .default_name = &name, .pane = .right } });
    name[0] = 'b';
    try t.expectEqualStrings("a.zip", u.dialog.?.compress.default_name);
    u.closeDialog();
    try t.expect(u.dialog == null);
}

test "archive password prompt answers and cancels" {
    var u = ui.WindowUi.init(t.allocator);
    defer u.deinit();
    try u.askArchivePassword("C:\\s.zip", "s.zip", false);
    try t.expect(u.dialog.? == .archive_password);
    try u.answerPassword("hunter2");
    try t.expect(u.dialog == null);
    const a = u.takePasswordAnswer().?;
    defer t.allocator.free(a.password.?);
    try t.expectEqualStrings("hunter2", a.password.?);
    try t.expect(u.takePasswordAnswer() == null);

    try u.askArchivePassword("C:\\s.zip", "s.zip", true);
    try u.openDialog(.new_folder); // another dialog cancels the prompt
    try t.expect(u.takePasswordAnswer().?.password == null);
    try u.askArchivePassword("C:\\s.zip", "s.zip", true);
    u.closeDialog();
    try t.expect(u.takePasswordAnswer().?.password == null);
}

test "conflict prompt" {
    var u = ui.WindowUi.init(t.allocator);
    defer u.deinit();
    try t.expect(u.takeConflictAnswer() == null);
    try u.askConflict(.{ .kind = .copy, .dest_dir = "C:\\b", .source = str.testEntry("C:\\a", "x.txt", false), .existing = str.testEntry("C:\\b", "x.txt", false), .conflict_index = 0, .total_conflicts = 2 });
    try t.expectEqualStrings("C:\\b\\x.txt", u.conflict.?.existing.path);
    u.resolveConflict(.keep_both, true);
    try t.expect(u.conflict == null);
    const a = u.takeConflictAnswer().?;
    try t.expectEqual(ui.ConflictChoice.keep_both, a.choice);
    try t.expect(a.apply_all);
    u.cancelConflict(); // no prompt open: no answer
    try t.expect(u.takeConflictAnswer() == null);
}

test "inline rename" {
    var u = ui.WindowUi.init(t.allocator);
    defer u.deinit();
    const e = str.testEntry("C:\\a", "old.txt", false);
    try u.startInlineRename(e, .left, "archive://C:\\x.zip|");
    try t.expect(u.inline_rename == null);
    try u.startInlineRename(e, .left, "C:\\a");
    try t.expectEqualStrings("old.txt", u.inline_draft.items);
    try t.expect(u.isInlineRenaming(.left, "C:\\a\\old.txt"));
    try u.setInlineDraft("  old.txt ");
    try t.expect((try u.commitInlineRename()) == null);
    try u.startInlineRename(e, .left, "C:\\a");
    try u.setInlineDraft(" new.txt ");
    const r = (try u.commitInlineRename()).?;
    defer {
        str.freeEntry(t.allocator, r.entry);
        t.allocator.free(r.new_name);
    }
    try t.expectEqualStrings("new.txt", r.new_name);
    try t.expect(u.inline_rename == null);
    try t.expectEqual(.batch, ui.renameMode(2));
}

test "quick look steps skip archives and wrap" {
    var u = ui.WindowUi.init(t.allocator);
    defer u.deinit();
    const list = [_]@import("../core/fs/types.zig").FileEntry{
        str.testEntry("C:\\a", "1.png", false),
        str.testEntry("C:\\a", "2.zip", false),
        str.testEntry("C:\\a", "3.txt", false),
    };
    try u.openQuickLook(list[1]);
    try t.expect(u.quick_look == null);
    try u.toggleQuickLook(list[0]);
    try t.expectEqualStrings("1.png", u.quick_look.?.name);
    try t.expectEqualStrings("3.txt", (try u.stepQuickLook(&list, 1)).?.name);
    try t.expectEqualStrings("1.png", (try u.stepQuickLook(&list, 1)).?.name);
    try t.expectEqualStrings("3.txt", (try u.stepQuickLook(&list, -1)).?.name);
    try u.toggleQuickLook(null);
    try t.expect(u.quick_look == null);
    try u.openFolderProperties("C:\\a\\Sub", null);
    try t.expectEqualStrings("Sub", u.properties.?.name);
    try t.expect(u.properties.?.is_dir);
    u.closeProperties();
    try t.expect(u.properties == null);
}
