# Backend contract: `git` (ext/git)

Source: `/home/user/velofiles-ref/ext/git/src` (~2.8k LOC Rust, 9 files). TSX module name `"git"`, class `Git`.

## 0. Binding conventions (apply to all six extensions)

- `#[module] impl X { pub fn ... }` -> static method `X.camelCase(...)`. Sync `pub fn` runs on the UI thread and blocks it. `pub async fn` -> returns a Promise; body runs on a worker via `blocking(...)` (nsh-core thread pool) and resolves on the UI thread.
- `Result<T,String>` -> Promise/return value that **throws** the string on `Err`. `Option<T>` -> `T | null`. `u32/i32` -> JS number; `f64` -> JS number. `Vec<T>` -> array. `Vec<bool>`/`Vec<String>` plain arrays.
- `#[derive(JsObject)]` struct -> plain JS object with camelCase keys (`is_repo_root` -> `isRepoRoot`). `#[derive(PropEnum)]` enum -> string union of lowerCamelCase variant names (`KeepBoth` -> `"keepBoth"`, `SevenZ` -> `"sevenZ"`).
- **There are no pushed events, channels, callbacks or streams in any extension.** All "live" behavior is job-handle + `pollX(jobId)` polling driven by TS timers, or a `take*()` drain call. The port may keep that exact model (recommended: zero TSX change) .
- For `git` the TS poll cadences are: `GIT_POLL_MS = 45` (job poll), `GIT_WATCH_POLL_MS = 250` (`takeDirtyRepos`).

## 1. Exported API

### 1.1 Enum `GitStatusKind` (string union)
`"none" | "clean" | "ignored" | "untracked" | "added" | "deleted" | "modified" | "conflict"`.
Bubbling priority (dirty_rank): conflict 5 > modified 4 > deleted 3 > added 2 > untracked 1; clean/ignored/none = 0.

### 1.2 Structs
- `GitEnvironment { available: bool, version: string, executablePath: string, error?: string|null }`
- `GitEntryStatus { path: string, status: GitStatusKind, isRepoRoot: bool, branch?: string|null, ahead: u32, behind: u32 }`  (`branch/ahead/behind` populated only for repo roots)
- `GitRepoSummary { repoRoot: string, branch: string, detached: bool, ahead: u32, behind: u32, modifiedCount: u32, stagedCount: u32, untrackedCount: u32, conflictCount: u32, isClean: bool }`
- `GitPollSnapshot { jobId: u32, done: bool, repoSummary?: GitRepoSummary|null, updates: GitEntryStatus[] }` (updates are incremental: each poll drains newly resolved entries)

### 1.3 Methods (all static on `Git`)
| Method | Params | Returns | Semantics |
|---|---|---|---|
| `isAvailable()` | - | `bool` | sync; cached probe (`probe_environment(false).available`) |
| `probeEnvironment(force: bool)` | | `GitEnvironment` | sync; `force=false` returns cached env |
| `probeEnvironmentAsync(force)` | | `Promise<GitEnvironment>` | same on worker; on worker panic returns `{available:false, error:"Git probe worker failed"}` |
| `setExecutablePath(path: string)` | `""` = auto-detect from PATH | `GitEnvironment` | sync; clears the entire status cache, trims path, force re-probes |
| `setExecutablePathAsync(path)` | | `Promise<GitEnvironment>` | async variant |
| `startDirQuery(dirPath: string, childPaths: string[], childIsDirs: bool[], includeIgnored: bool, scanChildRepos: bool, localDrivesOnly: bool, timeoutSecs: u32, maxChildRepos: u32, maxConcurrency: u32, force: bool)` | | `u32 jobId` | sync-return, work runs on a spawned thread. Clamps: timeout 1..60 s, maxChildRepos 1..256, maxConcurrency 1..4. If `dirPath` empty, or `localDrivesOnly` and path not on DRIVE_FIXED/DRIVE_RAMDISK (or UNC), job is created already `done` with no updates |
| `pollJob(jobId)` | | `GitPollSnapshot \| null` | drains pending updates; `null` when job unknown/released |
| `releaseJob(jobId)` | | void | cancels + removes job |
| `cancelAllJobs()` | | void | |
| `invalidatePath(path)` | | void | drops cached status/discovery overlapping `path` (and ancestors/descendants) |
| `clearCache()` | | void | clears status cache, dir->repo discovery cache, error cooldowns |
| `setWatchedRepos(repoRoots: string[])` | | void | replaces watched repo set (max 16 repos; extra ignored). Watcher spawn/stop happens off-thread |
| `stopAllWatchers()` | | void | stops all watchers; releases directory handles (TS calls before delete/exit) |
| `unwatchUnder(paths: string[])` | | void | **synchronously** stops watchers whose root is equal/nested under any path, so deletes succeed (call before delete/trash) |
| `takeDirtyRepos()` | | `string[]` | drains repo roots whose debounced change window settled; also invalidates their cached status |

### 1.4 Query job semantics (`startDirQuery`)
1. Resolve nearest enclosing repo root of `dirPath` (cached walk-up looking for `.git` dir or `.git` file for worktrees/submodules).
2. **Inside a repo**: run (or reuse cached) `git status`; for every child with status != `none` push a `GitEntryStatus`; set `repoSummary`. Single batch, then `done`.
3. **Outside a repo** and `scanChildRepos`: among direct child *directories* with a `.git` marker (up to `maxChildRepos`), scan each with up to `maxConcurrency` worker threads; each pushes a `GitEntryStatus{isRepoRoot:true, status: rootStatus, branch, ahead, behind}`; `repoSummary` stays null.
4. Folder status = bubbled max-priority dirty status of descendants, `clean` if tracked and clean, `none` if ignored (unless `includeIgnored` -> `ignored`), `.git` always `none`.

## 2. Internal architecture

- `lib.rs`: thin API forwarding (async variants use `blocking`).
- `cli.rs`: global `Mutex<CliConfig{custom_path, cached_env}>`. Detect: custom path must be a file; else walk `PATH` (adds `.exe` suffix variant) else literal `git`. Probe `git --version` with 3 s timeout, strip `"git version "`. `run_git` = spawn with `--no-optional-locks -c core.quotepath=false <args>`, env `GIT_OPTIONAL_LOCKS=0`, `GIT_TERMINAL_PROMPT=0`, `LC_ALL=C`, stdin null, stdout/stderr piped, `CREATE_NO_WINDOW`. Two reader threads drain pipes; parent polls `try_wait` every 8 ms; on deadline kill + join and error `"git command timed out after Nms"`; non-zero exit -> trimmed stderr or `"git exited with status N"`.
- `status.rs`: command `git status --porcelain=v2 --branch -z --untracked-files=normal --ignored=matching` -> hand-written parser of NUL-delimited records (`# branch.oid/head/ab`, `1`/`2` (rename: extra NUL-separated orig path)/`u`/`?`/`!`). Builds per-file map + folder bubbling map (`bubble_ancestors` walks `/` prefixes up to repo root `""`) + `GitRepoSummary` counts. `resolve_entry(path,is_dir,include_ignored)` computes entry status via repo-relative POSIX key (case-folded on Windows).
- `cache.rs`: global per-repo LRU keyed by normalized root; **single-flight** dedupe via `in_flight` set + `Condvar`, `ERROR_COOLDOWN = 20 s` after a failed scan, `MAX_CACHE_TTL = 30 s`, `FINGERPRINT_RECHECK_AGE = 800 ms` (entry is reused if `.git` metadata fingerprint unchanged), dir->repo-root discovery cache, `ignored_paths` snapshot used by the watcher to drop ignored-dir events.
- `discovery.rs`: normalization (strip `\\?\`, lowercase, `\`->`/`), walk-up to `.git`, resolve `gitdir:` pointer files, `git_meta_fingerprint` = hash of mtime/len of `HEAD`, `index`, current branch ref, `packed-refs`. `is_local_fixed_drive` via `GetDriveTypeW`.
- `jobs.rs`: global `Mutex<HashMap<u32,Arc<JobInner{cancelled,done,state}>>>`, `NEXT_JOB_ID` atomic from 1. One spawned thread per job; child-repo scan uses a shared `VecDeque` + N workers. Cancellation = `AtomicBool` checked between steps (a running `git` child is not killed early; it is bounded by `timeout`).
- `watcher.rs`: per repo a `RepoWatchGroup` = recursive `SubtreeWatcher` on the work tree + one on the resolved git dir (when `.git` is a gitdir pointer). Each watcher = dedicated thread using overlapped `ReadDirectoryChangesW` (32 KB u32-aligned buffer, `bWatchSubtree=TRUE`) waiting on `WaitForMultipleObjects([stop_event, io_event])`; stop = `SetEvent` + `CancelIoEx` + join, handle closed immediately. Noise filter (`should_ignore_event`): drop empty rel / bare `.git`; under `.git/` drop `objects`, `logs`, `hooks`, `info`, any `*.lock`, `gc.pid`, `commit_editmsg` (same filter for an external linked gitdir); for work-tree paths drop anything under a `.gitignore`-matched prefix known from the cached snapshot (`cache::is_known_ignored`); keep `.git/index`, `HEAD`, `refs/**`. Kernel overflow (0 bytes) = refresh anyway. Debounce: `DEBOUNCE_QUIET = 320 ms`, `DEBOUNCE_MAX_WAIT = 1400 ms`; pending map `repo_key -> DirtyWindow`; `take_dirty_repos` drains settled windows and calls `cache::invalidate_repo_only` (status snapshot + cooldown only; discovery entries preserved). Generation counter `WATCHER_GEN` cancels stale async (re)starts; thread joins on stop are offloaded to a throwaway thread (synchronous in `unwatch_under`).
- `types.rs`: exported types above.

## 3. OS APIs used (exhaustive)

kernel32 (declared by hand `extern "system"` in source, so direct port):
- `CreateFileW(path, FILE_LIST_DIRECTORY=0x1, FILE_SHARE_READ|WRITE|DELETE=0x7, NULL, OPEN_EXISTING=3, FILE_FLAG_BACKUP_SEMANTICS=0x02000000 | FILE_FLAG_OVERLAPPED=0x40000000, NULL)` on directories
- `ReadDirectoryChangesW(h, buf, len, bWatchSubtree=TRUE, filter = FILE_NOTIFY_CHANGE_FILE_NAME 0x1 | DIR_NAME 0x2 | SIZE 0x8 | LAST_WRITE 0x10, &bytes, &OVERLAPPED, NULL)`
- `CreateEventW` (manual-reset), `SetEvent`, `ResetEvent`, `CloseHandle`, `CancelIoEx`, `GetOverlappedResult(bWait=0)`, `WaitForMultipleObjects(2, handles, FALSE, INFINITE)`; `OVERLAPPED { Internal, InternalHigh, Offset, OffsetHigh, hEvent }`; result struct `FILE_NOTIFY_INFORMATION { NextEntryOffset u32, Action u32, FileNameLength u32 (bytes), FileName u16[] }` (parsed by hand)
- `GetDriveTypeW(root)` (DRIVE_FIXED=3, DRIVE_RAMDISK=6)
- Process spawn: `CreateProcessW` equivalent of `std::process::Command` with `CREATE_NO_WINDOW = 0x08000000`, piped stdin(null)/stdout/stderr, env overrides, cwd. Requires anonymous pipes (`CreatePipe`, `SetHandleInformation(HANDLE_FLAG_INHERIT)`), `STARTF_USESTDHANDLES`, `WaitForSingleObject`/`GetExitCodeProcess`/`TerminateProcess`.
- Child exe: external `git.exe` (found via `PATH`; no Windows built-in). No COM, no registry, no WinRT, no pipes of its own, no services.

## 4. Crate dependencies

| Crate | Use | Zig replacement |
|---|---|---|
| `nsh-core` 0.9.0 | binding macros (`#[module]`, `JsObject`, `PropEnum`, `blocking`) | replaced by myzig framework binding layer (not a library gap) |
| (std only otherwise) | threads, `Command`, `Mutex`, `HashMap`, `fs` | `std.Thread`, `std.process.Child` (or hand `CreateProcessW`), `std.Thread.Mutex`, `std.HashMap` |

No third-party crates. Porting `Command` with timeout/kill and concurrent pipe draining is the only non-trivial std dependency; `std.process.Child` in Zig 0.17 does not do timeouts, so use `CreateProcessW` + two reader threads + `WaitForSingleObject(timeout)` + `TerminateProcess`. Optional future: replace the `git` CLI by reading `.git/index` directly (large effort; not recommended).

## 5. TSX call sites
| TS method | Prod call sites (file: count) | Total prod | Test refs |
|---|---|---|---|
| `isAvailable` | - (no `Git.isAvailable` call; bare-name refs: components/QuickLauncherModal.tsx, components/settings/SettingsGeneralSection.tsx, store/launcher.ts, store/prefs.ts, App.tsx) | 0 | 2 |
| `probeEnvironment` | - (UNUSED by UI) | 0 | 2 |
| `probeEnvironmentAsync` | store/gitStatus.ts: 1 | 1 | 2 |
| `setExecutablePath` | - (UNUSED by UI) | 0 | 2 |
| `setExecutablePathAsync` | store/gitStatus.ts: 1 | 1 | 2 |
| `startDirQuery` | store/gitStatus.ts: 1 | 1 | 2 |
| `pollJob` | store/gitStatus.ts: 1 | 1 | 2 |
| `releaseJob` | store/gitStatus.ts: 1 | 1 | 2 |
| `cancelAllJobs` | store/gitStatus.ts: 1 | 1 | 2 |
| `invalidatePath` | store/gitStatus.ts: 1 | 1 | 2 |
| `clearCache` | store/gitStatus.ts: 1 | 1 | 2 |
| `setWatchedRepos` | store/gitWatch.ts: 1 | 1 | 2 |
| `stopAllWatchers` | store/gitStatus.ts: 1, store/gitWatch.ts: 1 | 2 | 2 |
| `unwatchUnder` | store/actionsDelete.ts: 2 | 2 | 2 |
| `takeDirtyRepos` | store/gitWatch.ts: 1 | 1 | 2 |

Total prod call sites: 14. Files importing `"git"` (value or type imports, non-test): 5.

Importers: components/GitStatusBadge.tsx, components/settings/SettingsGitSection.tsx, store/actionsDelete.ts, store/gitStatus.ts, store/gitWatch.ts

Notes: `GitStatusKind` is imported as a type by `components/GitStatusBadge.tsx` and `components/settings/SettingsGitSection.tsx`. Runtime behavior is concentrated in `store/gitStatus.ts` (job lifecycle, 45 ms poll timer, per-pane record), `store/gitWatch.ts` (250 ms `takeDirtyRepos` poll, repo-root set up to 16), `store/actionsDelete.ts` (`unwatchUnder` before delete/trash). `isAvailable`, sync `probeEnvironment`, sync `setExecutablePath` are not used by production TSX (only tests) but cost nothing to keep.

## 6. Porting notes / risks
- Easiest extension: no COM, no hard crate gaps. Requires `git.exe` present at runtime (feature degrades to `available:false`).
- Risk: correct overlapped `ReadDirectoryChangesW` lifecycle (stop must release the handle synchronously, tests rely on removing the repo dir after `stopAllWatchers`). Keep the stop-event + `CancelIoEx` + wait-for-completion order.
- Risk: porcelain v2 parse edge cases (rename records consume two NUL fields; `u` records have 10 space fields before path; paths contain spaces so split with bounded field counts).
- Keep `LC_ALL=C` and `core.quotepath=false`, `-z` to stay locale- and encoding-safe; convert child path bytes UTF-8 <-> UTF-16 at the boundary.
