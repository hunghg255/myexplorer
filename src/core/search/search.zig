//! core/search: VeloFiles' quick-search backend (ext/quick-search) in Zig.
//! Launcher apps, a compact file index (MFT + USN journal when elevated,
//! directory walks otherwise, or the index service over a named pipe),
//! query parsing with filter prefixes, acronym and pinyin matching, MRU
//! ranking and the inline calculator. The service executable reuses the
//! index parts (src/service/).
//!
//!     const engine = try search.Engine.create(gpa, io, .{});
//!     defer engine.destroy();
//!     try engine.hydrateMru(saved);
//!     try engine.startIndex(&.{});              // all fixed drives
//!     var st = try engine.snapshot(gpa);        // main thread; `status` probes (job)
//!     try search.SearchJob.start(gpa, engine, .{ .query = "vscode" }, ctx, onDone);
//!     try search.launchApp(gpa, hit.path);
const std = @import("std");

pub const types = @import("types.zig");
pub const State = types.State;
pub const Mode = types.Mode;
pub const Kind = types.Kind;
pub const SearchHit = types.SearchHit;
pub const SearchResponse = types.SearchResponse;
pub const IndexStatus = types.IndexStatus;
pub const MruEntry = types.MruEntry;

pub const engine = @import("engine.zig");
pub const Engine = engine.Engine;
pub const Config = engine.Config;

const async_mod = @import("async.zig");
pub const SearchJob = async_mod.SearchJob;
pub const SearchRequest = async_mod.SearchRequest;
pub const StatusJob = async_mod.StatusJob;

pub const query = @import("query.zig");
pub const Scope = query.Scope;
pub const parseQuery = query.parse;
pub const matcher = @import("matcher.zig");
pub const scoreCandidate = matcher.scoreCandidate;
pub const pinyin = @import("pinyin.zig");
pub const calc = @import("calc.zig");
pub const mru = @import("mru.zig");
pub const Mru = mru.Mru;
pub const apps = @import("apps.zig");

// Index parts shared with the service executable.
pub const volume = @import("volume.zig");
pub const VolumeIndex = volume.VolumeIndex;
pub const volume_paths = @import("volume_paths.zig");
pub const rank = @import("rank.zig");
pub const walk = @import("walk.zig");
pub const ntfs = @import("ntfs.zig");
pub const watch = @import("watch.zig");
pub const protocol = @import("protocol.zig");
pub const pipe_client = @import("pipe_client.zig");
pub const consts = @import("consts.zig");
pub const service_ctl = @import("service_ctl.zig");
pub const sys = @import("sys.zig");

/// Opens an app, shortcut, `.url`, `.msc` or `ms-settings:` URI.
pub const launchApp = sys.launchApp;
pub const launchErrorMessage = sys.launchErrorMessage;
pub const isElevated = sys.isElevated;
/// Relaunches the app elevated for in-process MFT indexing (UAC).
pub const relaunchAsAdmin = sys.relaunchAsAdmin;
/// One UAC prompt to install / remove the index service.
pub const installService = service_ctl.install;
pub const uninstallService = service_ctl.uninstall;
pub const installErrorMessage = service_ctl.installErrorMessage;

test {
    _ = @import("search_test.zig");
    _ = @import("engine_test.zig");
    // Analyse every function, Windows-only bodies included, on each target.
    std.testing.refAllDecls(@This());
    inline for (.{ types, engine, Engine, async_mod, SearchJob, StatusJob, query, matcher, pinyin, calc, mru, Mru, apps, volume, VolumeIndex, volume_paths, rank, walk, ntfs, watch, protocol, pipe_client, consts, service_ctl, sys, @import("indexer.zig"), @import("lnk.zig"), @import("lower.zig") }) |T| std.testing.refAllDecls(T);
}
