//! Index service installation and update detection, UI side (Rust
//! `service_ipc.rs`): where the service binary is, whether the installed
//! copy is older than the bundled one, and the elevated `--install` /
//! `--uninstall` runs of the service executable (one UAC prompt each).
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const consts = @import("consts.zig");
const sys = @import("sys.zig");
const win = @import("../../platform/win32/elevation.zig");

const is_windows = builtin.os.tag == .windows;

/// `%ProgramData%\MyExplorer\MyExplorerIndexService.exe`.
pub fn installedExePath(gpa: Allocator) Allocator.Error![]u8 {
    const base = sys.getEnv(gpa, "ProgramData") orelse try gpa.dupe(u8, "C:\\ProgramData");
    defer gpa.free(base);
    return std.mem.concat(gpa, u8, &.{ base, "\\", consts.program_data_dir, "\\", consts.service_exe_name });
}

fn isFile(io: Io, path: []const u8) bool {
    const st = Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return st.kind == .file;
}

/// The service binary shipped next to the app executable (not the installed copy).
pub fn locateBundled(gpa: Allocator, io: Io) ?[]u8 {
    const dir = std.process.executableDirPathAlloc(io, gpa) catch return null;
    defer gpa.free(dir);
    const path = std.fs.path.join(gpa, &.{ dir, consts.service_exe_name }) catch return null;
    if (isFile(io, path)) return path;
    gpa.free(path);
    return null;
}

/// The bundled binary, else the installed one.
pub fn locateAny(gpa: Allocator, io: Io) ?[]u8 {
    if (locateBundled(gpa, io)) |b| return b;
    const inst = installedExePath(gpa) catch return null;
    if (isFile(io, inst)) return inst;
    gpa.free(inst);
    return null;
}

/// Whether both files exist and their bytes differ.
pub fn filesDiffer(io: Io, a: []const u8, b: []const u8) bool {
    const cwd = Io.Dir.cwd();
    const fa = cwd.openFile(io, a, .{}) catch return false;
    defer fa.close(io);
    const fb = cwd.openFile(io, b, .{}) catch return false;
    defer fb.close(io);
    const sa = fa.stat(io) catch return false;
    const sb = fb.stat(io) catch return false;
    if (sa.kind != .file or sb.kind != .file) return false;
    if (sa.size != sb.size) return true;
    var ba: [65536]u8 = undefined;
    var bb: [65536]u8 = undefined;
    var ra = fa.reader(io, &.{});
    var rb = fb.reader(io, &.{});
    while (true) {
        const na = ra.interface.readSliceShort(&ba) catch return false;
        const nb = rb.interface.readSliceShort(&bb) catch return false;
        if (na != nb) return true;
        if (na == 0) return false;
        if (!std.mem.eql(u8, ba[0..na], bb[0..nb])) return true;
    }
}

pub const Semver = struct { u32, u32, u32 };

/// "0.2.0", "v1.4.2-rc.1", "2.1" -> (major, minor, patch); null when invalid.
pub fn parseSemver(raw: []const u8) ?Semver {
    const t = std.mem.trimStart(u8, std.mem.trim(u8, raw, &std.ascii.whitespace), "vV");
    const core = std.mem.trim(u8, t[0 .. std.mem.indexOfAny(u8, t, "-+") orelse t.len], &std.ascii.whitespace);
    if (core.len == 0) return null;
    var parts = std.mem.splitScalar(u8, core, '.');
    var out: Semver = .{ 0, 0, 0 };
    inline for (0..3) |i| {
        if (parts.next()) |part| {
            out[i] = std.fmt.parseInt(u32, part, 10) catch return null;
        } else if (i == 0) return null;
    }
    return out;
}

fn semverLess(a: Semver, b: Semver) bool {
    if (a[0] != b[0]) return a[0] < b[0];
    if (a[1] != b[1]) return a[1] < b[1];
    return a[2] < b[2];
}

/// Offer the bundled service as an update? By version when the running
/// service reports one (never a downgrade), else when the binaries differ.
pub fn isBundledNewer(bundled: []const u8, running: ?[]const u8, binaries_differ: bool) bool {
    if (running) |r| if (parseSemver(bundled)) |b| if (parseSemver(r)) |rv| return semverLess(rv, b);
    return binaries_differ;
}

const CacheKey = struct { bundled_size: u64, bundled_mtime: i96, installed_size: u64, installed_mtime: i96, path_hash: u64 };
var cache_lock: Io.Mutex = .init;
var cache: ?struct { key: CacheKey, differs: bool } = null;

/// Whether an installed service is older than the bundled binary.
pub fn isUpdateAvailable(gpa: Allocator, io: Io, connected: bool, running_version: ?[]const u8) bool {
    if (!is_windows) return false;
    const installed = installedExePath(gpa) catch return false;
    defer gpa.free(installed);
    if (!isFile(io, installed)) return false;
    const bundled = locateBundled(gpa, io) orelse return false;
    defer gpa.free(bundled);
    if (std.ascii.eqlIgnoreCase(bundled, installed)) return false;
    const running = if (connected) running_version else null;
    if (running) |r| if (parseSemver(consts.bundled_version) != null and parseSemver(r) != null) return isBundledNewer(consts.bundled_version, r, false);

    const sb = Io.Dir.cwd().statFile(io, bundled, .{}) catch return false;
    const si = Io.Dir.cwd().statFile(io, installed, .{}) catch return false;
    const key: CacheKey = .{
        .bundled_size = sb.size,
        .bundled_mtime = sb.mtime.toNanoseconds(),
        .installed_size = si.size,
        .installed_mtime = si.mtime.toNanoseconds(),
        .path_hash = std.hash.Wyhash.hash(0, bundled),
    };
    cache_lock.lockUncancelable(io);
    const cached: ?bool = if (cache) |c| (if (std.meta.eql(c.key, key)) c.differs else null) else null;
    cache_lock.unlock(io);
    const differs = cached orelse blk: {
        const d = filesDiffer(io, bundled, installed);
        cache_lock.lockUncancelable(io);
        cache = .{ .key = key, .differs = d };
        cache_lock.unlock(io);
        break :blk d;
    };
    return isBundledNewer(consts.bundled_version, running, differs);
}

/// Whether the service binary is installed (the pipe check is the caller's).
pub fn isInstalledOnDisk(gpa: Allocator, io: Io) bool {
    if (!is_windows) return false;
    const inst = installedExePath(gpa) catch return false;
    defer gpa.free(inst);
    return isFile(io, inst);
}

pub const InstallError = error{ Unsupported, NotFound, Cancelled, Failed, OutOfMemory };

/// The message the UI shows for an install error (Rust wording).
pub fn installErrorMessage(err: InstallError) []const u8 {
    return switch (err) {
        error.NotFound => "Could not locate " ++ consts.service_exe_name ++ ". Build it first with zig build -Dtarget=x86_64-windows-gnu.",
        error.Cancelled, error.Failed => "UAC elevation was cancelled or denied.",
        error.Unsupported => "Windows index service is only supported on Windows.",
        error.OutOfMemory => "Out of memory.",
    };
}

fn runElevated(gpa: Allocator, io: Io, arg: []const u8) InstallError!void {
    if (!is_windows) return error.Unsupported;
    const bin = locateAny(gpa, io) orelse return error.NotFound;
    defer gpa.free(bin);
    win.shellExecute(gpa, "runas", bin, arg, null, win.SW_HIDE) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.Cancelled => error.Cancelled,
        else => error.Failed,
    };
}

/// One UAC prompt: the service copies itself to ProgramData, registers and starts.
/// Returns once the elevated process started; poll the status for the result.
pub fn install(gpa: Allocator, io: Io) InstallError!void {
    return runElevated(gpa, io, "--install");
}

/// One UAC prompt: stop, delete and remove the service.
pub fn uninstall(gpa: Allocator, io: Io) InstallError!void {
    return runElevated(gpa, io, "--uninstall");
}

const testing = std.testing;

test "files differ detects identical and changed binaries" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.bin", .data = "myexplorer-service-v1-payload" });
    try tmp.dir.writeFile(io, .{ .sub_path = "b.bin", .data = "myexplorer-service-v1-payload" });
    try tmp.dir.writeFile(io, .{ .sub_path = "c.bin", .data = "myexplorer-service-v2-payload" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);
    var bufs: [4][512]u8 = undefined;
    const a = try std.fmt.bufPrint(&bufs[0], "{s}/a.bin", .{root});
    const b = try std.fmt.bufPrint(&bufs[1], "{s}/b.bin", .{root});
    const c = try std.fmt.bufPrint(&bufs[2], "{s}/c.bin", .{root});
    const missing = try std.fmt.bufPrint(&bufs[3], "{s}/missing.bin", .{root});
    try testing.expect(!filesDiffer(io, a, b));
    try testing.expect(filesDiffer(io, a, c));
    try tmp.dir.writeFile(io, .{ .sub_path = "c.bin", .data = "shorter" });
    try testing.expect(filesDiffer(io, a, c));
    try testing.expect(!filesDiffer(io, a, missing));
}

test "compares service versions without downgrading a newer installed service" {
    try testing.expectEqual(@as(?Semver, .{ 0, 2, 0 }), parseSemver("0.2.0"));
    try testing.expectEqual(@as(?Semver, .{ 1, 4, 2 }), parseSemver("v1.4.2-rc.1"));
    try testing.expectEqual(@as(?Semver, .{ 2, 1, 0 }), parseSemver("2.1"));
    try testing.expectEqual(@as(?Semver, null), parseSemver("invalid"));
    try testing.expect(parseSemver(consts.bundled_version) != null);
    try testing.expect(isBundledNewer("0.2.0", "0.1.0", true));
    try testing.expect(isBundledNewer("0.2.0", "0.1.0", false));
    try testing.expect(!isBundledNewer("0.1.0", "0.2.0", true));
    try testing.expect(!isBundledNewer("0.2.0", "0.2.0", true));
    try testing.expect(isBundledNewer("0.2.0", null, true));
    try testing.expect(!isBundledNewer("0.2.0", null, false));
    if (!is_windows) {
        try testing.expect(!isUpdateAvailable(testing.allocator, testing.io, true, "0.0.1"));
        try testing.expectError(error.Unsupported, install(testing.allocator, testing.io));
    }
}
