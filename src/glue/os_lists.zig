//! The OS lists every window shares (ui-state.md §2.4): drives, cloud
//! folders and WSL distributions, read by one job at startup, when a
//! window comes forward (at most every 2 s), on refresh and after deletes.
const std = @import("std");
const app = @import("../app/app.zig");
const os = @import("os.zig");
const Explorer = @import("explorer.zig").Explorer;

const Lists = struct {
    drives: []os.DriveInfo = &.{},
    cloud: []os.CloudItem = &.{},
    wsl: []os.WslItem = &.{},
};
const Task = os.Task(Lists, Explorer);

/// Starts the job unless one runs or the last was under `min_ms` ago.
pub fn refresh(ex: *Explorer, min_ms: i64) void {
    if (ex.drives_loading or !ex.shared.drivesRefreshDue(ex.now(), min_ms)) return;
    const t = Task.create(ex, work, done) catch return;
    ex.drives_loading = true;
    ex.shared.last_drives_refresh_ms = ex.now();
    t.submit();
}

fn work(t: *Task) anyerror!Lists {
    const ex = t.ex;
    const a = t.a();
    return .{
        .drives = ex.os.drives(ex.os.ctx, a, ex.io) catch &.{},
        .cloud = ex.os.cloudDrives(ex.os.ctx, a, ex.io) catch &.{},
        .wsl = ex.os.wslDistros(ex.os.ctx, a) catch &.{},
    };
}

fn done(t: *Task, r: anyerror!Lists) void {
    const ex = t.ex;
    ex.drives_loading = false;
    const l = r catch return;
    var changed = false;
    const a = t.a();
    const drives = a.alloc(app.shared.Drive, l.drives.len) catch return;
    for (l.drives, drives) |d, *o| o.* = .{ .path = d.path, .label = d.label, .total_bytes = d.total_bytes, .free_bytes = d.free_bytes };
    changed = (ex.shared.setDrives(drives, ex.now()) catch false) or changed;
    const cloud = a.alloc(app.shared.CloudDrive, l.cloud.len) catch return;
    for (l.cloud, cloud) |d, *o| o.* = .{ .path = d.path, .label = d.label, .provider = d.provider };
    changed = (ex.shared.setCloudDrives(cloud) catch false) or changed;
    const wsl = a.alloc(app.shared.WslDistro, l.wsl.len) catch return;
    for (l.wsl, wsl) |d, *o| o.* = .{ .name = d.name, .path = d.path, .version = @intCast(@min(d.version, 255)), .is_default = d.is_default };
    changed = (ex.shared.setWsl(wsl) catch false) or changed;
    if (changed) ex.redraw();
}
