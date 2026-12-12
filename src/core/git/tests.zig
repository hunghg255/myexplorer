//! Unit tests for core/git that need no `git` executable.
const std = @import("std");
const git = @import("git.zig");
const types = @import("types.zig");
const porcelain = @import("porcelain.zig");
const discovery = @import("discovery.zig");
const cache_mod = @import("cache.zig");
const tu = @import("../fs/testutil.zig");

const gpa = std.testing.allocator;
const eq = std.testing.expectEqual;
const eqs = std.testing.expectEqualStrings;
const Kind = types.StatusKind;

const fixture =
    "# branch.oid 0123456789abcdef0123456789abcdef01234567\x00" ++
    "# branch.head main\x00" ++
    "# branch.upstream origin/main\x00" ++
    "# branch.ab +2 -1\x00" ++
    "1 .M N... 100644 100644 100644 aaa bbb src/lib/a.zig\x00" ++
    "1 A. N... 000000 100644 100644 000 bbb docs/new file.md\x00" ++
    "1 .D N... 100644 100644 000000 aaa bbb gone/x.txt\x00" ++
    "2 R. N... 100644 100644 100644 aaa bbb R100 moved/b.txt\x00old/b.txt\x00" ++
    "u UU N... 1 2 3 4 aaa bbb ccc conflict/c.txt\x00" ++
    "? top.txt\x00" ++
    "? newdir/\x00" ++
    "! target/\x00" ++
    "! app.log\x00";

fn parseFixture(root: []const u8, style: porcelain.Style) !*porcelain.RepoStatus {
    return porcelain.parse(gpa, style, root, fixture, 7, 0);
}

test "porcelain v2: summary, counts and branch" {
    const r = try parseFixture("/repo", .posix);
    defer r.unref();
    try eqs("main", r.summary.branch);
    try eq(false, r.summary.detached);
    try eq(@as(u32, 2), r.summary.ahead);
    try eq(@as(u32, 1), r.summary.behind);
    try eq(@as(u32, 2), r.summary.staged_count); // A. and R.
    try eq(@as(u32, 3), r.summary.modified_count); // .M, .D, R.
    try eq(@as(u32, 2), r.summary.untracked_count);
    try eq(@as(u32, 1), r.summary.conflict_count);
    try eq(false, r.summary.is_clean);
    try eq(@as(u64, 7), r.fingerprint);
    try eqs("/repo", r.summary.repo_root);
}

test "folder bubbling keeps the highest priority" {
    const r = try parseFixture("/repo", .posix);
    defer r.unref();
    try eq(Kind.conflict, r.rootStatus());
    try eq(Kind.modified, r.dir_statuses.get("src").?);
    try eq(Kind.modified, r.dir_statuses.get("src/lib").?);
    try eq(Kind.added, r.dir_statuses.get("docs").?);
    try eq(Kind.deleted, r.dir_statuses.get("gone").?);
    try eq(Kind.modified, r.dir_statuses.get("moved").?); // a rename is a modification
    try eq(Kind.conflict, r.dir_statuses.get("conflict").?);
    try eq(Kind.untracked, r.dir_statuses.get("newdir").?);
    try eq(@as(?Kind, null), r.dir_statuses.get("target"));
    try eq(Kind.modified, r.file_statuses.get("moved/b.txt").?);
    try eq(@as(?Kind, null), r.file_statuses.get("old/b.txt"));
    try eq(Kind.added, r.file_statuses.get("docs/new file.md").?); // spaces in paths
}

test "resolveEntry: files, folders, untracked and ignored" {
    const r = try parseFixture("/repo", .posix);
    defer r.unref();
    var ar: std.heap.ArenaAllocator = .init(gpa);
    defer ar.deinit();
    const a = ar.allocator();
    const S = struct {
        fn st(r_: *porcelain.RepoStatus, al: std.mem.Allocator, p: []const u8, dir: bool, ign: bool) !Kind {
            return (try r_.resolveEntry(al, p, dir, ign)).status;
        }
    };
    try eq(Kind.modified, try S.st(r, a, "/repo/src/lib/a.zig", false, false));
    try eq(Kind.modified, try S.st(r, a, "/repo/src", true, false));
    try eq(Kind.added, try S.st(r, a, "/repo/docs/new file.md", false, false));
    try eq(Kind.untracked, try S.st(r, a, "/repo/top.txt", false, false));
    try eq(Kind.untracked, try S.st(r, a, "/repo/newdir", true, false));
    try eq(Kind.untracked, try S.st(r, a, "/repo/newdir/deep/file", false, false)); // inside an untracked dir
    try eq(Kind.none, try S.st(r, a, "/repo/target", true, false));
    try eq(Kind.ignored, try S.st(r, a, "/repo/target", true, true));
    try eq(Kind.ignored, try S.st(r, a, "/repo/target/debug/x", false, true));
    try eq(Kind.none, try S.st(r, a, "/repo/app.log", false, false));
    try eq(Kind.clean, try S.st(r, a, "/repo/untouched.txt", false, false));
    try eq(Kind.clean, try S.st(r, a, "/repo/untouched", true, false));
    try eq(Kind.none, try S.st(r, a, "/repo/.git", true, true));
    try eq(Kind.none, try S.st(r, a, "/repo/.git/HEAD", false, true));
    try eq(Kind.none, try S.st(r, a, "/elsewhere/file", false, false));
    try eq(Kind.none, try S.st(r, a, "/repository/file", false, false)); // not a path prefix
    const root = try r.resolveEntry(a, "/repo/", true, false);
    try eq(true, root.is_repo_root);
    try eq(Kind.conflict, root.status);
    try eqs("main", root.branch.?);
    try eq(@as(u32, 2), root.ahead);
}

test "porcelain v2: detached, initial, clean and submodules" {
    const det = try porcelain.parse(gpa, .posix, "/r", "# branch.oid abcdef0123456789\x00# branch.head (detached)\x00", 0, 0);
    defer det.unref();
    try eqs("abcdef0", det.summary.branch);
    try eq(true, det.summary.detached);
    try eq(true, det.summary.is_clean);
    try eq(Kind.clean, det.rootStatus());

    const init = try porcelain.parse(gpa, .posix, "/r", "# branch.oid (initial)\x00# branch.head main\x00? a.txt\x00", 0, 0);
    defer init.unref();
    try eqs("main", init.summary.branch);
    try eq(Kind.untracked, init.rootStatus());

    const empty = try porcelain.parse(gpa, .posix, "/r", "", 0, 0);
    defer empty.unref();
    try eqs("HEAD", empty.summary.branch);

    // Submodule with only untracked content shows as untracked, not modified.
    const sub = try porcelain.parse(gpa, .posix, "/r", "1 .M S..U 160000 160000 160000 aaa bbb libs/dep\x00", 0, 0);
    defer sub.unref();
    try eq(Kind.untracked, sub.file_statuses.get("libs/dep").?);
    try eq(@as(u32, 0), sub.summary.modified_count);
    // A modified submodule commit is a modification and the folder itself is dirty too.
    const sub2 = try porcelain.parse(gpa, .posix, "/r", "1 .M SC.. 160000 160000 160000 aaa bbb libs/dep\x00", 0, 0);
    defer sub2.unref();
    try eq(Kind.modified, sub2.dir_statuses.get("libs/dep").?);
    // Garbage and short records are skipped.
    const junk = try porcelain.parse(gpa, .posix, "/r", "1 .M too short\x00zzz\x00\x00? ok.txt\x00", 0, 0);
    defer junk.unref();
    try eq(@as(usize, 1), junk.file_statuses.count());
}

test "windows style keys are case-insensitive with forward-slash rel keys" {
    const r = try porcelain.parse(gpa, .windows, "C:\\Repo", "1 .M N... 100644 100644 100644 a b Src/Main.ZIG\x00", 0, 0);
    defer r.unref();
    var ar: std.heap.ArenaAllocator = .init(gpa);
    defer ar.deinit();
    const e = try r.resolveEntry(ar.allocator(), "c:\\REPO\\src\\main.zig", false, false);
    try eq(Kind.modified, e.status);
    const d = try r.resolveEntry(ar.allocator(), "C:\\repo\\SRC", true, false);
    try eq(Kind.modified, d.status);
    const k = try discovery.normalizePathKeyStyle(gpa, .windows, " C:/Users/X/ ");
    defer gpa.free(k);
    try eqs("c:\\users\\x", k);
    const root = try discovery.normalizePathKeyStyle(gpa, .windows, "C:\\\\");
    defer gpa.free(root);
    try eqs("c:\\", root);
    const px = try discovery.normalizePathKeyStyle(gpa, .posix, "/a/b//");
    defer gpa.free(px);
    try eqs("/a/b", px);
}

test "relative keys" {
    const a = (try discovery.repoRelativeKeyStyle(gpa, .posix, "/r/", "/r/x/y")).?;
    defer gpa.free(a);
    try eqs("x/y", a);
    const b = (try discovery.repoRelativeKeyStyle(gpa, .posix, "/r", "/r")).?;
    defer gpa.free(b);
    try eqs("", b);
    try eq(@as(?[]u8, null), try discovery.repoRelativeKeyStyle(gpa, .posix, "/r", "/rx/y"));
    const c = (try discovery.repoRelativeKeyStyle(gpa, .windows, "C:\\", "c:\\Users\\A")).?;
    defer gpa.free(c);
    try eqs("users/a", c);
}

test "discovery: walk up to .git, gitdir pointers and fingerprints" {
    var t = try tu.Tmp.init();
    defer t.deinit();
    try t.mkdir("r/.git");
    try t.mkdir("r/a/b");
    try t.write("r/a/b/f.txt", "x");
    const root = (try discovery.findRepoRoot(gpa, tu.io, t.path("r/a/b"))).?;
    defer gpa.free(root);
    try eqs(t.path("r"), root);
    const from_file = (try discovery.findRepoRoot(gpa, tu.io, t.path("r/a/b/f.txt"))).?;
    defer gpa.free(from_file);
    try eqs(t.path("r"), from_file);
    try eq(true, discovery.hasGitMarker(gpa, tu.io, t.path("r")));
    try eq(false, discovery.hasGitMarker(gpa, tu.io, t.path("r/a")));

    // A worktree: `.git` is a file pointing at the real git dir.
    try t.mkdir("real.git");
    try t.write("real.git/HEAD", "ref: refs/heads/main\n");
    try t.write("wt/.git", "gitdir: ../real.git\n");
    const gd = (try discovery.resolveGitDir(gpa, tu.io, t.path("wt"))).?;
    defer gpa.free(gd);
    try eqs(t.path("real.git"), gd);
    const wt_root = (try discovery.findRepoRoot(gpa, tu.io, t.path("wt"))).?;
    defer gpa.free(wt_root);
    try eqs(t.path("wt"), wt_root);

    const std_gd = (try discovery.resolveGitDir(gpa, tu.io, t.path("r"))).?;
    defer gpa.free(std_gd);
    try eqs(t.path("r/.git"), std_gd);

    const fp1 = discovery.metaFingerprint(gpa, tu.io, t.path("wt"));
    try std.testing.expect(fp1 != 0);
    try eq(fp1, discovery.metaFingerprint(gpa, tu.io, t.path("wt")));
    try t.write("real.git/HEAD", "ref: refs/heads/other-branch\n");
    try std.testing.expect(fp1 != discovery.metaFingerprint(gpa, tu.io, t.path("wt")));
    try t.write("real.git/index", "idx");
    try eq(@as(u64, 0), discovery.metaFingerprint(gpa, tu.io, t.path("empty-nothing")));
}

test "cache: LRU, root cache and invalidation" {
    var cli = try @import("cli.zig").Cli.init(gpa, tu.io);
    defer cli.deinit();
    var c: cache_mod.Cache = .init(gpa, tu.io, &cli);
    defer c.deinit();
    c.max_repos = 2;

    const mk = struct {
        fn f(root: []const u8) !*porcelain.RepoStatus {
            return porcelain.parse(gpa, .posix, root, "# branch.head main\x00", 0, 0);
        }
    }.f;
    try c.insert("/w/one", try mk("/w/one"));
    tu.io.sleep(.fromMilliseconds(2), .awake) catch {};
    try c.insert("/w/two", try mk("/w/two"));
    tu.io.sleep(.fromMilliseconds(2), .awake) catch {};
    try c.insert("/w/three", try mk("/w/three")); // evicts /w/one (least recently used)
    try eq(@as(usize, 2), c.repoCount());
    try eq(false, c.isKnownIgnored("/w/one", "x"));

    try c.seedRoot("/w/two/sub", "/w/two");
    try c.seedRoot("/other", null);
    try eq(@as(usize, 2), c.rootCount());
    var ar: std.heap.ArenaAllocator = .init(gpa);
    defer ar.deinit();
    try eqs("/w/two", (try c.cachedFindRepoRoot(ar.allocator(), "/w/two/sub/")).?);
    try eq(@as(?[]u8, null), try c.cachedFindRepoRoot(ar.allocator(), "/other"));

    c.invalidateRepoOnly("/w/two");
    try eq(@as(usize, 1), c.repoCount());
    try eq(@as(usize, 2), c.rootCount()); // discovery stays
    c.invalidatePath("/w/two/sub"); // overlaps the root entry (and ancestors)
    try eq(@as(usize, 1), c.rootCount());
    c.invalidatePath("/w"); // contains /w/three
    try eq(@as(usize, 0), c.repoCount());
    try c.insert("/w/three", try mk("/w/three"));
    c.clearAll();
    try eq(@as(usize, 0), c.repoCount());
    try eq(@as(usize, 0), c.rootCount());

    try std.testing.expect(cache_mod.overlaps("/a/b", "/a"));
    try std.testing.expect(cache_mod.overlaps("/a", "/a/b"));
    try std.testing.expect(cache_mod.overlaps("/a", "/a"));
    try std.testing.expect(!cache_mod.overlaps("/a/b", "/a/bc"));
    try std.testing.expect(!cache_mod.overlaps("/ab", "/a"));
}

test "cache: a failing scan starts a cooldown unless forced" {
    var g = try git.Git.create(gpa, tu.io);
    defer g.destroy();
    var ar: std.heap.ArenaAllocator = .init(gpa);
    defer ar.deinit();
    const env = try g.setExecutablePath(ar.allocator(), "/definitely/not/here/git");
    try eq(false, env.available);
    try std.testing.expect(std.mem.startsWith(u8, env.error_message.?, "Git executable not found"));
    try eq(false, g.isAvailable());
    try std.testing.expectError(error.CommandFailed, g.cache.getOrScan("/tmp", 2, false));
    try std.testing.expectError(error.Cooldown, g.cache.getOrScan("/tmp", 2, false));
    try std.testing.expectError(error.CommandFailed, g.cache.getOrScan("/tmp", 2, true));
    g.clearCache(); // clears cooldowns
    try std.testing.expectError(error.CommandFailed, g.cache.getOrScan("/tmp", 2, false));
}

test "ignored folder snapshot filters watcher noise" {
    var g = try git.Git.create(gpa, tu.io);
    defer g.destroy();
    const r = try parseFixture("/w/repo", .posix);
    try g.cache.insert("/w/repo", r);
    // Watcher events carry the normalized key ("\\w\\repo" on Windows).
    const key = try discovery.normalizePathKey(gpa, "/w/repo");
    defer gpa.free(key);
    const w = &g.watcher;
    try eq(true, w.shouldIgnoreEvent(key, "target/debug/x.o", false));
    try eq(true, w.shouldIgnoreEvent(key, "app.log", false));
    try eq(false, w.shouldIgnoreEvent(key, "src/main.zig", false));
    try eq(true, w.shouldIgnoreEvent(key, ".git", false));
    try eq(true, w.shouldIgnoreEvent(key, ".git/objects/ab/cdef", false));
    try eq(true, w.shouldIgnoreEvent(key, ".git/index.lock", false));
    try eq(true, w.shouldIgnoreEvent(key, ".git/logs/HEAD", false));
    try eq(true, w.shouldIgnoreEvent(key, ".git/COMMIT_EDITMSG", false));
    try eq(false, w.shouldIgnoreEvent(key, ".git/index", false));
    try eq(false, w.shouldIgnoreEvent(key, ".git/HEAD", false));
    try eq(false, w.shouldIgnoreEvent(key, ".git/refs/heads/main", false));
    try eq(true, w.shouldIgnoreEvent(key, "", false));
    try eq(true, w.shouldIgnoreEvent(key, "hooks/pre-commit", true));
    try eq(false, w.shouldIgnoreEvent(key, "HEAD", true));
    try eq(true, w.shouldIgnoreEvent(key, "refs/x.lock", true));
}

test "debounce: quiet window, max wait, drain and invalidation" {
    var g = try git.Git.create(gpa, tu.io);
    defer g.destroy();
    var ar: std.heap.ArenaAllocator = .init(gpa);
    defer ar.deinit();
    const a = ar.allocator();
    const w = &g.watcher;
    try g.cache.insert("/w/repo", try parseFixture("/w/repo", .posix));
    try eq(@as(usize, 1), g.cache.repoCount());

    w.notifyChange("/w/repo", ".git/objects/aa"); // noise: nothing opens
    try eq(@as(usize, 0), (try g.takeDirtyRepos(a)).len);
    w.notifyChange("/w/repo", "src/a.zig");
    w.notifyChange("/w/repo/", "src/b.zig");
    try eq(@as(usize, 0), (try g.takeDirtyRepos(a)).len); // still inside the 320 ms window
    try eq(@as(usize, 1), g.cache.repoCount());
    w.quiet_ms = 0;
    const ready = try g.takeDirtyRepos(a);
    try eq(@as(usize, 1), ready.len);
    try eqs("/w/repo", ready[0]);
    try eq(@as(usize, 0), g.cache.repoCount()); // its status was dropped
    try eq(@as(usize, 0), (try g.takeDirtyRepos(a)).len); // drained

    w.quiet_ms = 1_000_000;
    w.max_wait_ms = 0;
    w.notifyChange("/w/repo2", "x");
    try eq(@as(usize, 1), (try g.takeDirtyRepos(a)).len);
    try eq(@as(i64, 320), @import("watch.zig").debounce_quiet_ms);
    try eq(@as(i64, 1400), @import("watch.zig").debounce_max_wait_ms);
}

test "watched repos: limit of 16, replacement, unwatchUnder, stopAll" {
    var g = try git.Git.create(gpa, tu.io);
    defer g.destroy();
    var names: [20][]const u8 = undefined;
    for (&names, 0..) |*n, i| n.* = try std.fmt.allocPrint(gpa, "/w/repos/r{d}", .{i});
    defer for (names) |n| gpa.free(n);
    try g.setWatchedRepos(&names);
    try eq(@as(usize, 16), g.watchedRepoCount());
    try g.setWatchedRepos(&.{ "/w/repos/r1", "/w/repos/r1/", "/w/other" });
    try eq(@as(usize, 2), g.watchedRepoCount());
    try eq(true, g.watcher.isWatching("/w/other"));
    g.unwatchUnder(&.{"/w/repos"}); // r1 lives under it
    try eq(@as(usize, 1), g.watchedRepoCount());
    g.unwatchUnder(&.{"/w/other/deep/inside"}); // a repo containing the path
    try eq(@as(usize, 0), g.watchedRepoCount());
    try g.setWatchedRepos(&.{"/w/x"});
    g.watcher.notifyChange("/w/x", "a");
    g.stopAllWatchers();
    try eq(@as(usize, 0), g.watchedRepoCount());
    var ar: std.heap.ArenaAllocator = .init(gpa);
    defer ar.deinit();
    g.watcher.quiet_ms = 0;
    try eq(@as(usize, 0), (try g.takeDirtyRepos(ar.allocator())).len); // pending changes were forgotten
}

test "notify buffer parsing" {
    const w = @import("watch_win.zig");
    var buf: [128]u8 = @splat(0);
    var off: usize = 0;
    const names = [_][]const u8{ "src\\a.zig", "b" };
    for (names, 0..) |n, i| {
        var wide: [16]u16 = undefined;
        const len = try std.unicode.wtf8ToWtf16Le(&wide, n);
        const rec_len = std.mem.alignForward(usize, 12 + len * 2, 4);
        std.mem.writeInt(u32, buf[off..][0..4], if (i + 1 == names.len) 0 else @intCast(rec_len), .little);
        std.mem.writeInt(u32, buf[off + 4 ..][0..4], 3, .little);
        std.mem.writeInt(u32, buf[off + 8 ..][0..4], @intCast(len * 2), .little);
        for (wide[0..len], 0..) |c, k| std.mem.writeInt(u16, buf[off + 12 + k * 2 ..][0..2], c, .little);
        off += rec_len;
    }
    var ar: std.heap.ArenaAllocator = .init(gpa);
    defer ar.deinit();
    const parsed = try w.parseNotifyNames(ar.allocator(), &buf, off);
    try eq(@as(usize, 2), parsed.len);
    try eqs("src\\a.zig", parsed[0]);
    try eqs("b", parsed[1]);
    try eq(@as(usize, 0), (try w.parseNotifyNames(ar.allocator(), &buf, 5)).len);
}

test "queries without git finish at once and can be released" {
    tu.startJobs();
    defer tu.stopJobs();
    var g = try git.Git.create(gpa, tu.io);
    defer g.destroy();
    var ar: std.heap.ArenaAllocator = .init(gpa);
    defer ar.deinit();
    const a = ar.allocator();
    _ = try g.setExecutablePath(a, "/definitely/not/here/git");

    const empty = try g.startDirQuery("  ", &.{}, .{});
    const p0 = (try g.pollJob(a, empty)).?;
    try eq(true, p0.done);
    try eq(@as(usize, 0), p0.updates.len);
    try eq(@as(?types.RepoSummary, null), p0.repo_summary);

    const no_git = try g.startDirQuery("/tmp", &.{.{ .path = "/tmp/x", .is_dir = false }}, .{});
    var turns: usize = 0;
    while (!(try g.pollJob(a, no_git)).?.done) : (turns += 1) {
        if (turns > 5000) return error.Timeout;
        tu.io.sleep(.fromMilliseconds(2), .awake) catch {};
    }
    g.releaseJob(no_git);
    try eq(@as(?types.PollSnapshot, null), try g.pollJob(a, no_git));
    g.cancelAllJobs();
    try eq(@as(?types.PollSnapshot, null), try g.pollJob(a, empty));
}
