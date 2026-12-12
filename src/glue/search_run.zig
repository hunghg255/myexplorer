//! Running launcher items (VeloFiles `activateLauncherItem`) and the index
//! service actions (install / update / uninstall with one UAC prompt,
//! relaunch elevated). Process and shell work runs on core/jobs workers.
const std = @import("std");
const app = @import("../app/app.zig");
const search = @import("../core/search/search.zig");
const jobs = @import("../core/jobs.zig");
const L = @import("../i18n/i18n.zig").L;
const glue_search = @import("search_glue.zig");
const Search = glue_search.Search;
const Win = @import("window.zig").Win;
const Allocator = std.mem.Allocator;

pub fn run(s: *Search, item: app.launcher.Item, w_in: ?*Win, reveal: bool) void {
    const ex = s.ex;
    const action = app.launcher.action(item, reveal);
    if (app.launcher.tracksUsage(item) and item.path.len > 0) s.recordUsage(item.path);
    switch (action) {
        .copy_text => |v| {
            ex.copyText(v);
            var buf: [160]u8 = undefined;
            s.notice(L.launcher.bufPrintIn(&buf, myzigLocale(), .copiedCalc, .{ .value = v }) catch v);
            return;
        },
        .launch_app => |target| {
            LaunchJob.start(s, target) catch {};
            s.close();
            return;
        },
        .open_external => |p| {
            if (!ex.openPath(p)) {
                s.notice(L.common.text(.unknownError));
                return;
            }
            s.close();
            return;
        },
        else => {},
    }
    const w = w_in orelse glue_search.primaryWin(ex) orelse {
        // No window: open one at the folder.
        const dir = switch (action) {
            .navigate => |p| p,
            .reveal => |r| r.parent,
            .open_tag_view => |c| app.tags.viewPath(c),
            .open_tagged => |r| r.parent,
            else => unreachable,
        };
        ex.openWindow(.{ .initial_path = dir }) catch {};
        s.close();
        return;
    };
    switch (action) {
        .navigate => |p| w.tabs.navigate(p, null, .{}) catch {},
        .reveal => |r| w.tabs.navigateAndSelect(r.parent, r.path) catch {},
        .open_tag_view => |c| w.tabs.navigate(app.tags.viewPath(c), null, .{}) catch {},
        .open_tagged => |r| {
            if (isDir(ex.io, r.path)) {
                w.tabs.navigate(r.path, null, .{}) catch {};
            } else if (!ex.openPath(r.path)) {
                w.tabs.navigateAndSelect(r.parent, r.path) catch {};
            }
        },
        else => unreachable,
    }
    s.close();
    if (s.focus.func) |f| f(s.focus.ctx, w);
    ex.redraw();
}

fn isDir(io: std.Io, path: []const u8) bool {
    const st = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return st.kind == .directory;
}

fn myzigLocale() []const u8 {
    return @import("myzig").i18n.locale();
}

/// `launchApp` on a worker; a failure shows as the launcher's notice.
const LaunchJob = struct {
    job: jobs.Job = .{ .run = work, .done = done },
    s: *Search,
    target: []u8,
    err: ?search.sys.LaunchError = null,

    fn start(s: *Search, target: []const u8) !void {
        const j = try s.gpa.create(LaunchJob);
        errdefer s.gpa.destroy(j);
        j.* = .{ .s = s, .target = try s.gpa.dupe(u8, target) };
        jobs.submit(&j.job);
    }

    fn work(jb: *jobs.Job) void {
        const j: *LaunchJob = @fieldParentPtr("job", jb);
        search.launchApp(j.s.gpa, j.target) catch |e| {
            j.err = e;
        };
    }

    fn done(jb: *jobs.Job) void {
        const j: *LaunchJob = @fieldParentPtr("job", jb);
        const gpa = j.s.gpa;
        defer {
            gpa.free(j.target);
            gpa.destroy(j);
        }
        const e = j.err orelse return;
        if (e == error.Cancelled) return;
        const msg = search.launchErrorMessage(gpa, j.target, e) catch return;
        defer gpa.free(msg);
        j.s.notice(msg);
    }
};

/// An index service action (UAC) on a worker, then status polls.
const ServiceJob = struct {
    job: jobs.Job = .{ .run = work, .done = done },
    s: *Search,
    action: glue_search.ServiceAction,
    err: ?search.service_ctl.InstallError = null,

    fn work(jb: *jobs.Job) void {
        const j: *ServiceJob = @fieldParentPtr("job", jb);
        const r = if (j.action == .uninstalling) search.uninstallService(j.s.gpa, j.s.ex.io) else search.installService(j.s.gpa, j.s.ex.io);
        r catch |e| {
            j.err = e;
        };
    }

    fn done(jb: *jobs.Job) void {
        const j: *ServiceJob = @fieldParentPtr("job", jb);
        const s = j.s;
        defer s.gpa.destroy(j);
        if (j.err) |e| {
            s.service_action = .none;
            if (e != error.Cancelled) s.notice(search.installErrorMessage(e));
            s.changed();
            return;
        }
        s.notice(switch (j.action) {
            .uninstalling => L.launcher.text(.removedService),
            .updating => L.launcher.text(.updatedService),
            else => L.launcher.text(.installingService),
        });
        s.service_polls = if (j.action == .uninstalling) glue_search.service_uninstall_polls else glue_search.service_install_polls;
        s.service_update_dismissed = false;
        s.next_status_ms = s.ex.now() + glue_search.service_poll_ms;
        s.ex.ensureTick();
    }
};

fn startService(s: *Search, action: glue_search.ServiceAction) void {
    if (s.service_action != .none) return;
    const j = s.gpa.create(ServiceJob) catch return;
    j.* = .{ .s = s, .action = action };
    s.service_action = action;
    s.notice(switch (action) {
        .uninstalling => L.launcher.text(.uninstallingService),
        .updating => L.launcher.text(.updatingService),
        else => L.launcher.text(.installingService),
    });
    jobs.submit(&j.job);
}

/// Installs the index service, or updates it when one is installed.
pub fn installService(s: *Search) void {
    const update = if (s.status) |st| st.service_installed else false;
    startService(s, if (update) .updating else .installing);
}

pub fn uninstallService(s: *Search) void {
    startService(s, .uninstalling);
}

/// Starts an elevated copy of the app (in-process MFT indexing).
pub fn relaunchAsAdmin(s: *Search) void {
    search.relaunchAsAdmin(s.gpa, s.ex.io, s.args) catch |e| {
        if (e != error.Cancelled) s.notice(L.common.text(.unknownError));
        return;
    };
    s.notice(L.launcher.text(.relaunchAdmin));
}
