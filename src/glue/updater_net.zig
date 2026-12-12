//! The network `Source` of updater_glue.zig: myzig's updater plugin
//! (third_party/myzig/plugins/updater) reading the manifest of the latest
//! GitHub release, downloading the new executable (SHA-256 and, with a
//! public key, Ed25519 checked) and putting it in place of the running one.
//! Needs the `updater` module (build.zig, see the wiring notes).
const std = @import("std");
const builtin = @import("builtin");
const updater = @import("updater");
const glue = @import("updater_glue.zig");
const Allocator = std.mem.Allocator;

pub const Options = struct {
    current: []const u8,
    /// `myzig-update.pub`; null accepts unsigned manifests (checksum only).
    public_key: ?[]const u8 = null,
    /// Null: the latest release of `updater_glue.github_repo`.
    manifest_url: ?[]const u8 = null,
};

/// The manifest of this platform in the latest release.
pub fn defaultManifestUrl(buf: []u8) []const u8 {
    const os = switch (builtin.target.os.tag) {
        .windows => "windows",
        .macos => "macos",
        else => "linux",
    };
    return std.fmt.bufPrint(buf, "{s}/releases/latest/download/update-{s}-{s}.json", .{ glue.repo_url, os, @tagName(builtin.target.cpu.arch) }) catch "";
}

pub const Net = struct {
    gpa: Allocator,
    io: std.Io,
    client: std.http.Client,
    u: updater.Updater,
    url_buf: [256]u8 = undefined,
    /// What the last check found, for `download` (strings in `arena`).
    arena: std.heap.ArenaAllocator,
    last: ?updater.Update = null,
    mutex: std.Io.Mutex = .init,

    pub fn create(gpa: Allocator, io: std.Io, o: Options) !*Net {
        const n = try gpa.create(Net);
        n.* = .{ .gpa = gpa, .io = io, .client = .{ .allocator = gpa, .io = io }, .u = undefined, .arena = .init(gpa) };
        const url = o.manifest_url orelse defaultManifestUrl(&n.url_buf);
        n.u = .{ .gpa = gpa, .io = io, .client = &n.client, .manifest_url = url, .current = o.current, .public_key = o.public_key };
        // What the last update left (the old executable, a stale download).
        n.u.cleanup();
        return n;
    }

    pub fn destroy(n: *Net) void {
        n.client.deinit();
        n.arena.deinit();
        n.gpa.destroy(n);
    }

    pub fn source(n: *Net) glue.Source {
        return .{ .ctx = n, .check = check, .download = download, .install = install, .relaunch = relaunch };
    }

    fn of(ctx: *anyopaque) *Net {
        return @ptrCast(@alignCast(ctx));
    }

    fn check(ctx: *anyopaque, arena: Allocator) anyerror!?glue.Found {
        const n = of(ctx);
        const found = (try n.u.check(arena)) orelse return null;
        n.mutex.lockUncancelable(n.io);
        defer n.mutex.unlock(n.io);
        _ = n.arena.reset(.retain_capacity);
        const a = n.arena.allocator();
        var keep = found;
        keep.version = try a.dupe(u8, found.version);
        keep.url = try a.dupe(u8, found.url);
        keep.notes = try a.dupe(u8, found.notes);
        n.last = keep;
        return .{ .version = found.version, .notes = found.notes };
    }

    fn download(ctx: *anyopaque, arena: Allocator, progress: *glue.Progress) anyerror![]const u8 {
        const n = of(ctx);
        n.mutex.lockUncancelable(n.io);
        const up = n.last orelse {
            n.mutex.unlock(n.io);
            return error.NothingToDownload;
        };
        n.mutex.unlock(n.io);
        const P = struct {
            fn on(c: ?*anyopaque, done: u64, total: ?u64) void {
                const p: *glue.Progress = @ptrCast(@alignCast(c.?));
                p.received.store(done, .release);
                p.total.store(total orelse 0, .release);
            }
        };
        return n.u.download(arena, up, .{ .ctx = progress, .func = P.on });
    }

    fn install(ctx: *anyopaque, staged: []const u8) anyerror!void {
        try of(ctx).u.install(staged);
    }

    fn relaunch(ctx: *anyopaque) anyerror!void {
        try of(ctx).u.relaunch(&.{});
    }
};
