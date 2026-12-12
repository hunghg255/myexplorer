//! Integration tests that run the real `git` (skipped when it is absent).
const std = @import("std");
const git = @import("git.zig");
const cli = @import("cli.zig");
const types = @import("types.zig");
const tu = @import("../fs/testutil.zig");

const gpa = std.testing.allocator;
const eq = std.testing.expectEqual;
const eqs = std.testing.expectEqualStrings;
const Kind = types.StatusKind;

fn sh(cwd: []const u8, args: []const []const u8) !void {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.appendSlice(gpa, &.{ "-c", "user.email=t@example.com", "-c", "user.name=T", "-c", "commit.gpgsign=false", "-c", "init.defaultBranch=main" });
    try argv.appendSlice(gpa, args);
    const out = try cli.runRaw(gpa, tu.io, "git", cwd, argv.items, 20_000);
    defer out.deinit(gpa);
    switch (out) {
        .ok => {},
        .failed => |m| {
            std.debug.print("git failed: {s}\n", .{m});
            return error.GitFailed;
        },
    }
}

fn needGit(g: *git.Git, a: std.mem.Allocator) !void {
    const env = try g.probeEnvironment(a, true);
    if (!env.available) return error.SkipZigTest;
}

fn wait(g: *git.Git, a: std.mem.Allocator, id: git.JobId, updates: *std.ArrayList(types.EntryStatus), summary: *?types.RepoSummary) !void {
    var turns: usize = 0;
    while (true) : (turns += 1) {
        if (turns > 5000) return error.Timeout;
        const p = (try g.pollJob(a, id)).?;
        try updates.appendSlice(a, p.updates);
        if (p.repo_summary) |s| summary.* = s;
        if (p.done) return;
        tu.io.sleep(.fromMilliseconds(2), .awake) catch {};
    }
}

fn find(updates: []const types.EntryStatus, path: []const u8) ?types.EntryStatus {
    for (updates) |u| if (std.mem.eql(u8, u.path, path)) return u;
    return null;
}

test "environment probe finds git and reports its version" {
    var g = try git.Git.create(gpa, tu.io);
    defer g.destroy();
    var ar: std.heap.ArenaAllocator = .init(gpa);
    defer ar.deinit();
    try needGit(g, ar.allocator());
    const env = try g.probeEnvironment(ar.allocator(), false);
    try std.testing.expect(env.available);
    try std.testing.expect(env.version.len > 0);
    try std.testing.expect(!std.mem.startsWith(u8, env.version, "git version"));
    try std.testing.expect(env.executable_path.len > 0);
    try eq(true, g.isAvailable());
    // Back to auto-detection after a bad custom path.
    const bad = try g.setExecutablePath(ar.allocator(), "/no/such/git");
    try eq(false, bad.available);
    const again = try g.setExecutablePath(ar.allocator(), "");
    try eq(true, again.available);
}

test "directory query inside a real repository" {
    tu.startJobs();
    defer tu.stopJobs();
    var g = try git.Git.create(gpa, tu.io);
    defer g.destroy();
    var ar: std.heap.ArenaAllocator = .init(gpa);
    defer ar.deinit();
    const a = ar.allocator();
    try needGit(g, a);

    var t = try tu.Tmp.init();
    defer t.deinit();
    try t.write("repo/a.txt", "one\n");
    try t.write("repo/sub/b.txt", "bee\n");
    try t.write("repo/.gitignore", "*.log\n");
    try sh(t.path("repo"), &.{"init"});
    try sh(t.path("repo"), &.{ "add", "-A" });
    try sh(t.path("repo"), &.{ "commit", "-m", "init" });
    try t.write("repo/a.txt", "changed\n"); // modified
    try t.write("repo/sub/new.txt", "n\n"); // untracked, bubbles to sub
    try t.write("repo/fresh/c.txt", "c\n"); // untracked folder
    try t.write("repo/debug.log", "log\n"); // ignored

    const root = t.path("repo");
    const kids = [_]git.Child{
        .{ .path = t.path("repo/a.txt"), .is_dir = false },
        .{ .path = t.path("repo/sub"), .is_dir = true },
        .{ .path = t.path("repo/fresh"), .is_dir = true },
        .{ .path = t.path("repo/debug.log"), .is_dir = false },
        .{ .path = t.path("repo/.gitignore"), .is_dir = false },
        .{ .path = t.path("repo/.git"), .is_dir = true },
    };
    var updates: std.ArrayList(types.EntryStatus) = .empty;
    var summary: ?types.RepoSummary = null;
    const id = try g.startDirQuery(root, &kids, .{});
    try wait(g, a, id, &updates, &summary);
    try eq(Kind.modified, find(updates.items, t.path("repo/a.txt")).?.status);
    try eq(Kind.untracked, find(updates.items, t.path("repo/sub")).?.status);
    try eq(Kind.untracked, find(updates.items, t.path("repo/fresh")).?.status);
    try eq(@as(?types.EntryStatus, null), find(updates.items, t.path("repo/debug.log"))); // ignored: none
    const s = summary.?;
    try eqs("main", s.branch);
    try eq(false, s.detached);
    try eq(false, s.is_clean);
    try eq(@as(u32, 1), s.modified_count);
    try eq(@as(u32, 2), s.untracked_count);
    try eq(@as(u32, 0), s.staged_count);
    try eqs(root, s.repo_root);
    g.releaseJob(id);

    // With ignored badges and a forced refresh, the ignored file shows.
    updates.clearRetainingCapacity();
    const id2 = try g.startDirQuery(root, &kids, .{ .include_ignored = true, .force = true });
    try wait(g, a, id2, &updates, &summary);
    try eq(Kind.ignored, find(updates.items, t.path("repo/debug.log")).?.status);
    try eq(@as(?types.EntryStatus, null), find(updates.items, t.path("repo/.git")));
    // A clean tracked file gets "clean".
    const clean = find(updates.items, t.path("repo/.gitignore")).?;
    try eq(Kind.clean, clean.status);
}

test "child repositories of a folder outside any repository" {
    tu.startJobs();
    defer tu.stopJobs();
    var g = try git.Git.create(gpa, tu.io);
    defer g.destroy();
    var ar: std.heap.ArenaAllocator = .init(gpa);
    defer ar.deinit();
    const a = ar.allocator();
    try needGit(g, a);

    var t = try tu.Tmp.init();
    defer t.deinit();
    for ([_][]const u8{ "p/one", "p/two", "p/three" }) |r| {
        const f = try std.fmt.allocPrint(a, "{s}/f.txt", .{r});
        try t.write(f, "x\n");
        try sh(t.path(r), &.{"init"});
        try sh(t.path(r), &.{ "add", "-A" });
        try sh(t.path(r), &.{ "commit", "-m", "i" });
    }
    try t.write("p/two/dirty.txt", "d\n");
    try t.mkdir("p/plain");
    try t.write("p/file.txt", "f");
    // The temp dir sits inside this project's checkout: pretend `p` is in no repository.
    try g.cache.seedRoot(t.path("p"), null);

    const kids = [_]git.Child{
        .{ .path = t.path("p/one"), .is_dir = true },
        .{ .path = t.path("p/two"), .is_dir = true },
        .{ .path = t.path("p/three"), .is_dir = true },
        .{ .path = t.path("p/plain"), .is_dir = true },
        .{ .path = t.path("p/file.txt"), .is_dir = false },
    };
    var updates: std.ArrayList(types.EntryStatus) = .empty;
    var summary: ?types.RepoSummary = null;
    const off = try g.startDirQuery(t.path("p"), &kids, .{ .scan_child_repos = false });
    try wait(g, a, off, &updates, &summary);
    try eq(@as(usize, 0), updates.items.len);

    const id = try g.startDirQuery(t.path("p"), &kids, .{ .scan_child_repos = true, .max_concurrency = 3 });
    try wait(g, a, id, &updates, &summary);
    try eq(@as(?types.RepoSummary, null), summary);
    try eq(@as(usize, 3), updates.items.len);
    const two = find(updates.items, t.path("p/two")).?;
    try eq(true, two.is_repo_root);
    try eq(Kind.untracked, two.status);
    try eqs("main", two.branch.?);
    try eq(Kind.clean, find(updates.items, t.path("p/one")).?.status);

    // Capped at max_child_repos.
    updates.clearRetainingCapacity();
    const capped = try g.startDirQuery(t.path("p"), &kids, .{ .scan_child_repos = true, .max_child_repos = 1 });
    try wait(g, a, capped, &updates, &summary);
    try eq(@as(usize, 1), updates.items.len);
}

test "invalidation forces a fresh status" {
    tu.startJobs();
    defer tu.stopJobs();
    var g = try git.Git.create(gpa, tu.io);
    defer g.destroy();
    var ar: std.heap.ArenaAllocator = .init(gpa);
    defer ar.deinit();
    const a = ar.allocator();
    try needGit(g, a);
    var t = try tu.Tmp.init();
    defer t.deinit();
    try t.write("r/a.txt", "1\n");
    try sh(t.path("r"), &.{"init"});
    try sh(t.path("r"), &.{ "add", "-A" });
    try sh(t.path("r"), &.{ "commit", "-m", "i" });
    const kids = [_]git.Child{.{ .path = t.path("r/a.txt"), .is_dir = false }};
    var updates: std.ArrayList(types.EntryStatus) = .empty;
    var summary: ?types.RepoSummary = null;
    const id = try g.startDirQuery(t.path("r"), &kids, .{});
    try wait(g, a, id, &updates, &summary);
    try eq(true, summary.?.is_clean);

    try t.write("r/a.txt", "changed\n");
    g.invalidatePath(t.path("r"));
    updates.clearRetainingCapacity();
    const id2 = try g.startDirQuery(t.path("r"), &kids, .{});
    try wait(g, a, id2, &updates, &summary);
    try eq(false, summary.?.is_clean);
    try eq(Kind.modified, find(updates.items, t.path("r/a.txt")).?.status);
}
