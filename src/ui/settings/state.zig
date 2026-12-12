//! The Settings view's own state (kept by glue/settings_glue.zig's
//! `Settings`): the section shown, the "Find a setting" query and the
//! fields of the cards.
const myzig = @import("myzig");
const ui = myzig.ui;

pub const Section = enum {
    general,
    appearance,
    files,
    shortcuts,
    launcher,
    disktree,
    git,
    about,

    pub fn icon(s: Section) []const u8 {
        return switch (s) {
            .general => "settings",
            .appearance => "contrast",
            .files => "folder",
            .shortcuts => "keyboard",
            .launcher => "zap",
            .disktree => "chart-pie",
            .git => "git-branch",
            .about => "info",
        };
    }
};

pub const State = struct {
    section: Section = .general,
    query: ui.TextBuffer = .{},
    /// The installed-font picker: open, its filter.
    fonts_open: bool = false,
    font_filter: ui.TextBuffer = .{},
    /// The custom git executable field (filled from the pref once).
    git_path: ui.TextBuffer = .{},
    git_path_loaded: bool = false,
    /// "Copied" shows until this time (s, the view's clock).
    copied_until: f64 = 0,
    git_cleared_until: f64 = 0,
    /// A section asked for from elsewhere (update pill, release notes).
    requested: ?Section = null,
};
