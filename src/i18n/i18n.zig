//! The app's messages, in English and Simplified Chinese, checked at compile time.
//! One catalog per VeloFiles namespace (myzig builds catalogs at compile time, and
//! small ones build fast): `common.home` is `L.common.text(.home)`.
//!
//!     ui.text(c, L.common.text(.home), .{});
//!     ui.text(c, L.statusBar.t(c, .items, .{ .count = n }), .{});
const myzig = @import("myzig");

fn cat(comptime ns: []const u8) type {
    return myzig.i18n.Catalog(.{
        .source = "en",
        .files = .{
            .en = @embedFile("en/" ++ ns ++ ".json"),
            .zh = @embedFile("zh/" ++ ns ++ ".json"),
        },
    });
}

pub const L = struct {
    pub const common = cat("common");
    pub const quickAccess = cat("quickAccess");
    pub const tags = cat("tags");
    pub const accents = cat("accents");
    pub const kind = cat("kind");
    pub const group = cat("group");
    pub const tray = cat("tray");
    pub const app = cat("app");
    pub const tabs = cat("tabs");
    pub const addressBar = cat("addressBar");
    pub const commandBar = cat("commandBar");
    pub const sidebar = cat("sidebar");
    pub const home = cat("home");
    pub const statusBar = cat("statusBar");
    pub const fileList = cat("fileList");
    pub const shellMenu = cat("shellMenu");
    pub const detailsPane = cat("detailsPane");
    pub const properties = cat("properties");
    pub const dialogs = cat("dialogs");
    pub const batchRename = cat("batchRename");
    pub const conflict = cat("conflict");
    pub const transfer = cat("transfer");
    pub const dragGhost = cat("dragGhost");
    pub const trash = cat("trash");
    pub const quickLook = cat("quickLook");
    pub const launcher = cat("launcher");
    pub const diskTree = cat("diskTree");
    pub const settings = cat("settings");
    pub const actions = cat("actions");
    pub const git = cat("git");
    pub const releaseNotes = cat("releaseNotes");
    pub const shelf = cat("shelf");
    pub const errorBoundary = cat("errorBoundary");
    pub const toast = cat("toast");
    pub const nativeErrors = cat("nativeErrors");
};

test "catalogs compile" {
    const std = @import("std");
    try std.testing.expectEqualStrings("Home", L.common.text(.home));
    _ = L.common;
    _ = L.quickAccess;
    _ = L.tags;
    _ = L.accents;
    _ = L.kind;
    _ = L.group;
    _ = L.tray;
    _ = L.app;
    _ = L.tabs;
    _ = L.addressBar;
    _ = L.commandBar;
    _ = L.sidebar;
    _ = L.home;
    _ = L.statusBar;
    _ = L.fileList;
    _ = L.shellMenu;
    _ = L.detailsPane;
    _ = L.properties;
    _ = L.dialogs;
    _ = L.batchRename;
    _ = L.conflict;
    _ = L.transfer;
    _ = L.dragGhost;
    _ = L.trash;
    _ = L.quickLook;
    _ = L.launcher;
    _ = L.diskTree;
    _ = L.settings;
    _ = L.actions;
    _ = L.git;
    _ = L.releaseNotes;
    _ = L.shelf;
    _ = L.errorBoundary;
    _ = L.toast;
    _ = L.nativeErrors;
}
