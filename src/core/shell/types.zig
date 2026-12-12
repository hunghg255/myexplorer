//! Data types of core/shell (VeloFiles' os-shell, docs/port/backend-os-shell.md §1.1).
const std = @import("std");

/// A Rust `Result<T, String>`: OS failures keep their message (byte-exact
/// where the UI matches on it: `RECYCLE_TOO_LARGE:<limit>`,
/// `RECYCLE_UNAVAILABLE:`, `UNAVAILABLE: packaged release build required`).
pub fn Result(comptime T: type) type {
    return union(enum) {
        ok: T,
        err: []const u8,

        pub fn isOk(r: @This()) bool {
            return r == .ok;
        }
    };
}

/// Straight RGBA, rows top-down (icons, thumbnails, menu glyphs).
pub const Image = struct {
    width: u32,
    height: u32,
    rgba: []const u8,
};

pub const DriveKind = enum { unknown, removable, fixed, remote, cdrom, ramdisk };

pub const DriveInfo = struct {
    /// "Data (D:)", or "Local Disk (C:)" without a volume label.
    label: []const u8,
    /// "C:\\" (Windows), a mount point elsewhere.
    path: []const u8,
    total_bytes: u64,
    free_bytes: u64,
    /// The bare volume label ("" for none).
    volume_label: []const u8 = "",
    kind: DriveKind = .unknown,
};

pub const CloudDriveItem = struct {
    /// "onedrive", "icloud", "dropbox", "google-drive", "proton", "mega",
    /// "nutstore", "nextcloud", "owncloud", "synology", "pcloud", "box",
    /// "baidu", "aliyun" or "cloud".
    provider: []const u8,
    label: []const u8,
    path: []const u8,
};

pub const WslDistroItem = struct {
    name: []const u8,
    /// `\\wsl.localhost\<name>`
    path: []const u8,
    version: u32,
    is_default: bool,
};

pub const TrashItem = struct {
    /// The `$I` metadata path (Windows) or the trashed entry (elsewhere).
    id: []const u8,
    name: []const u8,
    original_path: []const u8,
    original_dir: []const u8,
    is_dir: bool,
    size: u64,
    /// Unix ms; 0 when unknown.
    deleted_ms: i64,
};

pub const TrashJobState = enum {
    running,
    done,
    cancelled,
    @"error",

    pub fn label(s: TrashJobState) []const u8 {
        return @tagName(s);
    }
};

pub const TrashJobProgress = struct {
    job_id: u32,
    state: TrashJobState,
    total_items: u32,
    processed_items: u32,
    total_bytes: u64,
    processed_bytes: u64,
    current_name: []const u8,
    /// With `.@"error"`: may start with `RECYCLE_TOO_LARGE:` / `RECYCLE_UNAVAILABLE:`.
    @"error": ?[]const u8,
};

pub const SystemIconRequest = struct {
    /// The caller's cache key (echoed back).
    key: []const u8,
    path: []const u8,
    is_dir: bool,
    extension: []const u8,
};

pub const SystemIconResult = struct {
    key: []const u8,
    icon: ?Image,
};

pub const DropEffect = enum { copy, move, link, none };

pub const ExternalDragResult = struct {
    effect: DropEffect = .none,
    cancelled: bool = true,
};

pub const MenuSource = enum { classic, packaged };

/// One row of a shell context menu, drawn by the app itself.
pub const ShellMenuItem = struct {
    /// Stable key for pinning: `verb:<verb>`, `pkg:<clsid>` or `label:<label>`.
    key: []const u8 = "",
    /// 1..0x7FFF: IContextMenu command; >= 0x10000: packaged
    /// IExplorerCommand; 0: separator or submenu.
    id: u32 = 0,
    label: []const u8 = "",
    /// The accelerator hint after a tab ("Ctrl+O"), if any.
    shortcut: ?[]const u8 = null,
    verb: []const u8 = "",
    icon: ?Image = null,
    enabled: bool = false,
    separator: bool = false,
    source: MenuSource = .classic,
    children: []const ShellMenuItem = &.{},
};

/// A live menu session: invoke an item or release it.
pub const ShellMenuResult = struct {
    /// 0 when no session was kept (nothing to show).
    session_id: u64,
    items: []const ShellMenuItem,
};

pub const PinnedFolder = struct {
    label: []const u8,
    path: []const u8,
};

pub const ShellIntegrationStatus = struct {
    available: bool = false,
    exe_path: []const u8 = "",
    default_folder_handler: bool = false,
    win_e_handler: bool = false,
};

/// Callback of an async call, on the main thread. `result` (and what it
/// points to) is valid only during the call: copy what you keep.
pub fn Done(comptime T: type) type {
    return *const fn (ctx: ?*anyopaque, result: anyerror!T) void;
}

test "results and states" {
    const R = Result(u32);
    const ok: R = .{ .ok = 3 };
    try std.testing.expect(ok.isOk());
    try std.testing.expectEqualStrings("error", TrashJobState.@"error".label());
    try std.testing.expectEqualStrings("running", TrashJobState.running.label());
}
