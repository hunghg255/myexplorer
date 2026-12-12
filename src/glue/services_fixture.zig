//! Tests' Services: the explorer Fixture (a temp dir, no window) plus the
//! services with no app (no tray, hotkey or popup), the search engine
//! indexing only the temp dir, and no shell probes.
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const Fixture = @import("explorer_test.zig").Fixture;
const services = @import("services.zig");
const Services = services.Services;

const t = std.testing;

pub const Harness = struct {
    f: Fixture,
    roots: [1][]const u8 = undefined,
    svc: *Services,

    pub fn init(h: *Harness, o: services.Options) !void {
        try h.f.init();
        errdefer h.f.deinit();
        h.roots = .{h.f.root};
        var opts = o;
        opts.settings.probe = false;
        opts.search.config = .{ .use_service = false, .use_mft = false, .fallback_roots = &h.roots, .app_roots = .{} };
        if (opts.version.len == 0 or std.mem.eql(u8, opts.version, "0.0.0")) opts.version = "0.5.0";
        h.svc = try Services.create(h.f.ex, opts);
    }

    pub fn deinit(h: *Harness) void {
        h.svc.destroy();
        h.f.deinit();
    }

    /// Ticks the services until `done` or ~5 s.
    pub fn waitFor(h: *Harness, ctx: anytype, comptime done: fn (@TypeOf(ctx)) bool) !void {
        var n: usize = 0;
        while (!done(ctx)) : (n += 1) {
            if (n > 2500) return error.Timeout;
            if (h.f.ex.now_override) |*v| v.* += 10;
            _ = h.svc.tick(h.f.ex.now());
            try t.io.sleep(.fromMilliseconds(2), .awake);
        }
    }
};
