//! The `git` executable: detection (custom path, PATH lookup), the version
//! probe, and `runGit` with a timeout (VeloFiles' cli.rs). Children run
//! without a console window (CREATE_NO_WINDOW) and with stdin closed.
const std = @import("std");
const builtin = @import("builtin");
const fs = @import("../fs/fs.zig");
const types = @import("types.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;
const is_windows = builtin.os.tag == .windows;

/// The result of a child process: stdout, or a message saying why not.
pub const Outcome = union(enum) {
    ok: []u8,
    failed: []u8,

    pub fn deinit(o: Outcome, gpa: Allocator) void {
        switch (o) {
            inline else => |s| gpa.free(s),
        }
    }
};

const Probed = struct {
    available: bool,
    version: []u8,
    exe: []u8,
    err: ?[]u8,

    fn free(p: Probed, gpa: Allocator) void {
        gpa.free(p.version);
        gpa.free(p.exe);
        if (p.err) |e| gpa.free(e);
    }
};

pub const Cli = struct {
    gpa: Allocator,
    io: Io,
    mutex: Io.Mutex = .init,
    custom_path: []u8,
    cached: ?Probed = null,

    pub fn init(gpa: Allocator, io: Io) !Cli {
        return .{ .gpa = gpa, .io = io, .custom_path = try gpa.alloc(u8, 0) };
    }

    pub fn deinit(c: *Cli) void {
        if (c.cached) |p| p.free(c.gpa);
        c.gpa.free(c.custom_path);
    }

    /// Sets the executable ("" = detect on PATH) and probes again.
    pub fn setExecutablePath(c: *Cli, out: Allocator, path: []const u8) !types.Environment {
        const trimmed = try c.gpa.dupe(u8, std.mem.trim(u8, path, " \t\r\n"));
        c.mutex.lockUncancelable(c.io);
        c.gpa.free(c.custom_path);
        c.custom_path = trimmed;
        if (c.cached) |p| p.free(c.gpa);
        c.cached = null;
        c.mutex.unlock(c.io);
        return c.probeEnvironment(out, true);
    }

    /// The cached environment, probing first when needed or `force`d.
    pub fn probeEnvironment(c: *Cli, out: Allocator, force: bool) !types.Environment {
        c.mutex.lockUncancelable(c.io);
        if (!force) if (c.cached) |p| {
            defer c.mutex.unlock(c.io);
            return env(out, p);
        };
        const custom = try c.gpa.dupe(u8, c.custom_path);
        c.mutex.unlock(c.io);
        defer c.gpa.free(custom);

        const probed = try c.detect(custom);
        c.mutex.lockUncancelable(c.io);
        defer c.mutex.unlock(c.io);
        if (std.mem.eql(u8, c.custom_path, custom)) {
            if (c.cached) |old| old.free(c.gpa);
            c.cached = probed;
            return env(out, probed);
        }
        defer probed.free(c.gpa);
        return env(out, probed);
    }

    fn env(out: Allocator, p: Probed) !types.Environment {
        return .{
            .available = p.available,
            .version = try out.dupe(u8, p.version),
            .executable_path = try out.dupe(u8, p.exe),
            .error_message = if (p.err) |e| try out.dupe(u8, e) else null,
        };
    }

    pub fn isAvailable(c: *Cli) bool {
        var arena: std.heap.ArenaAllocator = .init(c.gpa);
        defer arena.deinit();
        const e = c.probeEnvironment(arena.allocator(), false) catch return false;
        return e.available;
    }

    /// The configured executable, else the detected one, else "git"; caller frees.
    pub fn currentExecutable(c: *Cli, gpa: Allocator) ![]u8 {
        c.mutex.lockUncancelable(c.io);
        defer c.mutex.unlock(c.io);
        if (c.custom_path.len > 0) return gpa.dupe(u8, c.custom_path);
        if (c.cached) |p| if (p.exe.len > 0) return gpa.dupe(u8, p.exe);
        return gpa.dupe(u8, "git");
    }

    fn detect(c: *Cli, custom: []const u8) !Probed {
        const gpa = c.gpa;
        var resolved: []u8 = undefined;
        if (custom.len > 0) {
            const st = Io.Dir.cwd().statFile(c.io, custom, .{}) catch null;
            if (st == null or st.?.kind == .directory) return .{
                .available = false,
                .version = try gpa.alloc(u8, 0),
                .exe = try gpa.dupe(u8, custom),
                .err = try std.fmt.allocPrint(gpa, "Git executable not found: {s}", .{custom}),
            };
            resolved = try gpa.dupe(u8, custom);
        } else if (try c.resolveOnPath("git")) |found| {
            resolved = found;
        } else resolved = try gpa.dupe(u8, "git");
        errdefer gpa.free(resolved);

        const out = try runRaw(gpa, c.io, resolved, null, &.{"--version"}, 3000);
        switch (out) {
            .ok => |stdout| {
                defer gpa.free(stdout);
                var text = std.mem.trim(u8, stdout, " \t\r\n");
                if (std.mem.startsWith(u8, text, "git version ")) text = std.mem.trim(u8, text["git version ".len..], " \t");
                return .{ .available = text.len > 0, .version = try gpa.dupe(u8, text), .exe = resolved, .err = null };
            },
            .failed => |msg| {
                return .{
                    .available = false,
                    .version = try gpa.alloc(u8, 0),
                    .exe = if (custom.len == 0) blk: {
                        gpa.free(resolved);
                        break :blk try gpa.alloc(u8, 0);
                    } else resolved,
                    .err = msg,
                };
            },
        }
    }

    /// The first `name` (plus `.exe` on Windows) file along PATH.
    fn resolveOnPath(c: *Cli, name: []const u8) !?[]u8 {
        const gpa = c.gpa;
        const path_var = fs.getEnv(gpa, "PATH") orelse return null;
        defer gpa.free(path_var);
        var it = std.mem.tokenizeScalar(u8, path_var, if (is_windows) ';' else ':');
        while (it.next()) |dir| {
            const d = std.mem.trim(u8, dir, " \"");
            if (d.len == 0) continue;
            const cand = try fs.joinPath(gpa, d, name);
            if (isFile(c.io, cand)) return cand;
            if (is_windows) {
                const exe = std.fmt.allocPrint(gpa, "{s}.exe", .{cand}) catch |e| {
                    gpa.free(cand);
                    return e;
                };
                gpa.free(cand);
                if (isFile(c.io, exe)) return exe;
                gpa.free(exe);
            } else gpa.free(cand);
        }
        return null;
    }

    /// Runs `git <args>` in `repo_root` (optional locks off, no quoted paths).
    pub fn runGit(c: *Cli, repo_root: []const u8, args: []const []const u8, timeout_ms: u32) !Outcome {
        const gpa = c.gpa;
        const exe = try c.currentExecutable(gpa);
        defer gpa.free(exe);
        var full: std.ArrayList([]const u8) = .empty;
        defer full.deinit(gpa);
        try full.appendSlice(gpa, &.{ "--no-optional-locks", "-c", "core.quotepath=false" });
        try full.appendSlice(gpa, args);
        return runRaw(gpa, c.io, exe, repo_root, full.items, timeout_ms);
    }
};

fn isFile(io: Io, path: []const u8) bool {
    const st = Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return st.kind != .directory;
}

/// Spawns `exe args` (stdin closed, stdout and stderr captured, no window)
/// and waits up to `timeout_ms`; a timeout kills the child.
pub fn runRaw(gpa: Allocator, io: Io, exe: []const u8, cwd: ?[]const u8, args: []const []const u8, timeout_ms: u32) !Outcome {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.append(gpa, exe);
    try argv.appendSlice(gpa, args);
    const result = std.process.run(gpa, io, .{
        .argv = argv.items,
        .cwd = if (cwd) |d| .{ .path = d } else .inherit,
        .create_no_window = true,
        .stdout_limit = .limited(512 << 20),
        .stderr_limit = .limited(16 << 20),
        .timeout = .{ .duration = .{ .raw = .fromMilliseconds(timeout_ms), .clock = .awake } },
    }) catch |err| return .{ .failed = switch (err) {
        error.Timeout => try std.fmt.allocPrint(gpa, "git command timed out after {d}ms", .{timeout_ms}),
        error.OutOfMemory => return error.OutOfMemory,
        else => try std.fmt.allocPrint(gpa, "Failed to spawn git: {s}", .{@errorName(err)}),
    } };
    defer gpa.free(result.stderr);
    if (result.term.success()) return .{ .ok = result.stdout };
    gpa.free(result.stdout);
    const msg = std.mem.trim(u8, result.stderr, " \t\r\n");
    if (msg.len > 0) return .{ .failed = try gpa.dupe(u8, msg) };
    return .{ .failed = switch (result.term) {
        .exited => |code| try std.fmt.allocPrint(gpa, "git exited with status {d}", .{code}),
        else => try gpa.dupe(u8, "git was terminated"),
    } };
}
