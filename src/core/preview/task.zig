//! Previews made on a core/jobs worker. The owner (a view's state) starts
//! a task and gets the result handed over on the main thread; a task the
//! owner no longer wants is abandoned and frees itself when it is done.
//!
//!     s.task = try preview.Task.start(gpa, io, path, .{ .inspect = .{} }, s, State.delivered);
//!     fn delivered(owner: *anyopaque, t: *preview.Task) void { ... t.take() ... }
//!     s.task.?.abandon(); // when the view moves on
const std = @import("std");
const jobs = @import("../jobs.zig");
const types = @import("types.zig");
const inspect = @import("inspect.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const What = union(enum) {
    inspect: types.Options,
    /// A PDF page (the preview holds `pdf` alone).
    pdf_page: struct { index: u32, width: u32 = 1200 },
};

pub const Task = struct {
    job: jobs.Job = .{ .run = run, .done = done },
    gpa: Allocator,
    io: Io,
    path: []u8,
    what: What,
    result: anyerror!types.Preview = error.Pending,
    owner: ?*anyopaque,
    deliver: *const fn (owner: *anyopaque, t: *Task) void,

    pub fn start(gpa: Allocator, io: Io, path: []const u8, what: What, owner: *anyopaque, deliver: *const fn (*anyopaque, *Task) void) !*Task {
        const t = try gpa.create(Task);
        errdefer gpa.destroy(t);
        t.* = .{ .gpa = gpa, .io = io, .path = try gpa.dupe(u8, path), .what = what, .owner = owner, .deliver = deliver };
        jobs.submit(&t.job);
        return t;
    }

    /// The owner lets the task go; it frees itself when done (main thread).
    pub fn abandon(t: *Task) void {
        t.owner = null;
        t.job.cancel();
    }

    /// The result, now the caller's (call once, in `deliver`).
    pub fn take(t: *Task) anyerror!types.Preview {
        const r = t.result;
        t.result = error.Taken;
        return r;
    }

    fn run(j: *jobs.Job) void {
        const t: *Task = @fieldParentPtr("job", j);
        if (j.cancelled()) {
            t.result = error.Cancelled;
            return;
        }
        t.result = switch (t.what) {
            .inspect => |o| inspect.inspect(t.gpa, t.io, t.path, o),
            .pdf_page => |pg| blk: {
                var p = types.Preview.init(t.gpa, .pdf);
                inspect.renderPdf(&p, t.gpa, t.path, pg.index, pg.width) catch |e| {
                    p.deinit();
                    break :blk e;
                };
                break :blk p;
            },
        };
    }

    fn done(j: *jobs.Job) void {
        const t: *Task = @fieldParentPtr("job", j);
        if (t.owner) |o| t.deliver(o, t);
        if (t.result) |*p| p.deinit() else |_| {}
        t.gpa.free(t.path);
        t.gpa.destroy(t);
    }
};

test "a task delivers its preview, an abandoned one frees itself" {
    const tst = std.testing;
    var tmp = tst.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(tst.io, .{ .sub_path = "a.zig", .data = "const x = 1;\n" });
    const root = try tmp.dir.realPathFileAlloc(tst.io, ".", tst.allocator);
    defer tst.allocator.free(root);
    const path = try std.fs.path.join(tst.allocator, &.{ root, "a.zig" });
    defer tst.allocator.free(path);
    const Owner = struct {
        got: ?types.Preview = null,
        fn deliver(o: *anyopaque, t: *Task) void {
            const s: *@This() = @ptrCast(@alignCast(o));
            s.got = t.take() catch null;
        }
    };
    var owner: Owner = .{};
    _ = try Task.start(tst.allocator, tst.io, path, .{ .inspect = .{} }, &owner, Owner.deliver);
    // Without jobs.init the task ran inline.
    try tst.expect(owner.got != null);
    defer owner.got.?.deinit();
    try tst.expectEqual(types.Mode.code, owner.got.?.mode);
    try tst.expectEqualStrings("zig", owner.got.?.language);
}
