# Backend contract: `quick-search` (ext/quick-search)

Source: `/home/user/velofiles-ref/ext/quick-search` (~5.4k LOC: `lib.rs`, `index.rs`, `volume.rs`, `ntfs.rs`, `matcher.rs`, `calc.rs`, `apps.rs`, `fallback.rs`, `elevation.rs`, `service_ipc.rs`, `pinyin_util.rs`, `types.rs`, `build.rs`, and **a second executable** `src/bin/velofiles_index_service.rs`). TSX module `"quick-search"`, class `QuickSearch`. Binding conventions: see `backend-git.md` section 0. All state is process-global singletons; nothing is pushed to the UI (TS polls `status`/`statusAsync`, see `store/launcher.ts`).

## 1. Exported API

### 1.1 Structs
- `IndexStatus { state: "idle"|"indexing"|"ready"|"error", mode: "service"|"ntfs-mft"|"fallback"|"idle", isElevated: bool, serviceInstalled: bool, serviceConnected: bool, serviceUpdateAvailable: bool, indexedFiles: u32, indexedApps: u32, indexedVolumes: string[] (e.g. ["C:\\","D:\\"]), scanMs: f64, usnWatching: bool, error?: string|null }`
- `SearchHit { id: string (canonical path or launch target), kind: "app"|"file"|"folder", name: string, path: string, parentDir: string (or subtitle such as "System Tool"/"Start Menu"/"Desktop App" for apps), extension: string (lowercase, no dot; "" for folders/apps; apps use "exe" or ""), score: i32 }`
- `SearchResponse { items: SearchHit[], elapsedMs: f64 (rounded 0.01), totalIndexed: u32, calcResult?: string|null }`
- `MruEntry { path: string, count: u32 }` (input only)

### 1.2 Methods (static on `QuickSearch`)
| Method | Params | Returns | Semantics |
|---|---|---|---|
| `status()` | - | `IndexStatus` | sync. If engine state != idle, probes the service pipe (`Status` request, <=2.5 s timeout) and syncs mode/state; computes `serviceInstalled` (pipe reachable OR `%ProgramData%\VeloFiles\VeloFilesIndexService.exe` exists) and `serviceUpdateAvailable` |
| `statusAsync()` | | `Promise<IndexStatus>` | same on worker (TS uses this one from poll timers) |
| `startIndex(includeDrives: string[])` | `[]` = all local fixed NTFS drives (first char = drive letter) | `IndexStatus` (state `"indexing"` immediately) | sync return; work on thread `nsh-quick-search-indexer`. Bumps `generation` (cancels older workers). Order: (1) scan apps (~20-50 ms) so launcher is populated; (2) if service was previously the mode, send `Rebuild{includeDrives}`; (3) if service reachable (`Status` ok) => `mode:"service"`, attach, run 6 s `Heartbeat{idle}` loop; (4) else if elevated => in-proc NTFS MFT scan of each fixed drive in parallel (`ntfs-mft`, falls back to user-folder index if no drives / all failed); (5) else non-elevated fallback (user folders). State -> `"ready"`, `scanMs` = total elapsed (0.1 ms precision). If USN journals present, starts a 1.5 s USN polling loop |
| `stopIndex()` | | void | bumps generation, clears volumes/apps, state/mode `"idle"` |
| `setIdle(idle: bool)` | | void | records `UI_IDLE`; in service mode forwards `SetIdle{idle}` on a thread; idle also pauses in-proc USN polling |
| `search(query, scope, currentDir, limit)` | `scope`: `"all"|"apps"|"files"|"folder"` (unknown => all); `limit` clamp 1..200 | `SearchResponse` | sync. See 1.3 |
| `searchAsync(query, scope, currentDir, limit)` | | `Promise<SearchResponse>` | worker; on worker panic returns empty response |
| `launchApp(path)` | | `void` / throws `"Failed to launch “X”: ..."` | `cmd /C start "" <target>` hidden; handles `.exe`, `.lnk`, `.url`, `ms-settings:` URIs |
| `recordUsage(path)` | | void | MRU count++ keyed by `path.trim().to_lowercase()` |
| `hydrateMru(entries: MruEntry[])` | | void | `slot = max(slot, count)` |
| `isElevated()` | | `bool` | token elevation |
| `relaunchAsAdmin()` | | `void` / throws | `ShellExecuteW(verb "runas", current exe, SW_SHOWNORMAL)`; throws if result <= 32 (UAC denied) |
| `installService()` | | `void` / throws | locates `VeloFilesIndexService.exe` (next to app exe, then dev `target\release|debug`, then installed copy); `ShellExecuteW("runas", exe, "--install", SW_HIDE)`; throws `"UAC elevation was cancelled or denied."` or `"Could not locate VeloFilesIndexService.exe..."`. Returns when ShellExecute returns (not when install finishes; TS polls `status`) |
| `uninstallService()` | | same with `--uninstall` | |

### 1.3 Search semantics
- `parse_query(raw, scope)`: whitespace tokens (lowercased); `ext:stl,3mf` and `*.tsx` become extension filters (leading dots stripped); token containing `\` or `/` sets path mode; `= expr` or pure math expression sets `calcResult` (supports `+ - * / % ^`, unary +/-, parentheses, decimals; without leading `=` requires at least one operator and a digit and only math characters; number formatting trims trailing zeros, e.g. `"2.5"`, `"1024"`).
- Apps are included for scope `all|apps` when no ext filter. Files for `all|files|folder`; files only searched when tokens or ext filters exist, or scope is `folder` (then restricted to descendants of `currentDir`, `normalize_dir_prefix`).
- Scoring (`matcher.rs::score_single_token`, all case-insensitive): exact name 1000; exact stem 960; name prefix 820; substring 620 + 110 (word boundary) - 3*min(pos,40); pinyin-initials exact 760 / prefix 700 / contains 560-4*pos; full-pinyin prefix 650 / contains 510-2*pos; keyword (apps) 540; acronym/CamelCase/subsequence for ASCII tokens len 2..16 without `.` (`match_acronym_or_subseq`). Every token must match. Total = sum - `min(len,120)/3`. MRU boost added (`mru_boost`). Apps have a base `priority` (Start Menu 30/32, Desktop 22/20, built-in tools 18). Final sort: score desc, then shorter name; truncate to `limit`.
- Service mode: files go through a `Search` pipe request (6 s timeout); on failure falls back to local volumes.

## 2. Pipe protocol (UI <-> `VeloFilesIndexService.exe`)
- Pipe `\\.\pipe\velofiles-index-v1`, one request/response per connection, **UTF-8 JSON, newline-terminated, byte-mode**. Client retries: 3 attempts (12 if service was seen online), `WaitNamedPipeW(120 ms)`, backoff 1/3/5/8 ms; error 231 (PIPE_BUSY) and 2 (FILE_NOT_FOUND) retryable. Timeouts: 6000 ms for `Search`, 2500 ms for others. Response cap 8 MiB.
- Request (tag `cmd`, snake_case): `{"cmd":"status"}`, `{"cmd":"heartbeat","idle":bool}`, `{"cmd":"set_idle","idle":bool}`, `{"cmd":"rebuild","include_drives":["C"]}`, `{"cmd":"search","query":"","scope":"","current_dir":"","limit":50}`.
- Response (tag `kind`): `{"kind":"status","state","indexed_files","indexed_volumes":[],"scan_ms","usn_watching","error":null|string,"service_version":null|"0.4.1"}`, `{"kind":"search","items":[{"id","kind","name","path","parent_dir","extension","score"}],"elapsed_ms","total_indexed"}`, `{"kind":"ack","message"}`, `{"kind":"error","message"}`. (Port with `std.json`; a hand-rolled writer/parser is also fine.)
- Constants: `SERVICE_NAME = "VeloFilesIndexService"`, `SERVICE_DISPLAY_NAME = "VeloFiles Index Service"`, exe `VeloFilesIndexService.exe`, installed to `%ProgramData%\VeloFiles\`, legacy cleanup name `NshIndexService` + `%ProgramData%\NshFileExplorer\nsh-index-service.exe`. `BUNDLED_SERVICE_VERSION` = `nsh.json` `"version"` injected by `build.rs` (`VELOFILES_APP_VERSION`) -> in Zig inject from `build.zig` (read nsh.json or build option). Update detection: semver tuple compare when connected, else file size/mtime/content compare (cached).

## 3. Internal architecture
- `index.rs`: global `SearchEngine{inner: Arc<RwLock<EngineState>>, generation: AtomicU64}`. EngineState = state/mode strings, apps `Vec<AppRecord>`, volumes `Vec<VolumeIndex>`, MRU map, service mirror fields. Generation counter invalidates stale background threads (indexer, USN loop, heartbeat). `search_volumes` splits volumes into chunks (`CHUNK_SIZE = 131_072` records) over `available_parallelism` scoped worker threads with a shared task queue; each worker keeps a bounded top-K.
- `volume.rs`: `VolumeIndex` arena: one `Vec<u8>` name arena (UTF-8) + `entries: Vec<FileRecord>` (12 bytes: name offset/len+flags `FLAG_IS_DIR 1<<12`, `FLAG_DELETED 1<<13`, `FLAG_HAS_PINYIN 1<<14`, `NAME_LEN_MASK 0x0FFF`, FRN, parent idx) + `dirs: Vec<DirNode>` (12 bytes) + `frn_sorted: Vec<FrnEntry>` (10 bytes, binary-searched for USN rename/delete), `FRN_MASK = 0x0000_FFFF_FFFF_FFFF`, `NTFS_ROOT_FRN = 5`, `journal_id`, `next_usn`, `live_count`. Static asserts on struct sizes; designed for 2-5M files in low hundreds of MB. Path reconstruction by walking parent FRNs.
- `ntfs.rs`: `list_fixed_drives` (GetLogicalDriveStrings/GetDriveType==3/GetVolumeInformation fs name `NTFS`); `scan_ntfs_volume` (open `\\.\X:`, `FSCTL_QUERY_USN_JOURNAL`, loop `FSCTL_ENUM_USN_DATA` with `MFT_ENUM_DATA_V0{StartFileReferenceNumber, LowUsn=0, HighUsn=NextUsn or i64::MAX}` into a 64 KB u64-aligned buffer; first 8 bytes of each reply = next start FRN; parse `USN_RECORD_V2` records); `poll_usn_updates` (`FSCTL_READ_USN_JOURNAL`, ReasonMask CREATE|DELETE|RENAME_OLD|RENAME_NEW|CLOSE, ReturnOnlyOnClose 0, Timeout 0, BytesToWaitFor 0; apply create/rename/delete in place; returns 0 when the volume has no journal; the stored `journal_id` is passed as `UsnJournalID`); `scan_non_ntfs_volume` (multi-threaded dir traversal for ReFS/exFAT/FAT32) + `watch_non_ntfs_volume` (`ReadDirectoryChangesW`, filter FILE_NAME|DIR_NAME, subtree).
- `fallback.rs`: non-elevated index of CWD + `%USERPROFILE%\{Desktop,Documents,Downloads,Pictures,Music,Videos}`; depth <= 8, <= 45,000 entries per root, skips `node_modules .git .nsh target $Recycle.Bin System Volume Information` and symlinks; synthetic FRNs from 6 upward.
- `apps.rs`: Start Menu (`%ProgramData%` and `%APPDATA%` `Microsoft\Windows\Start Menu\Programs`), Desktop (`%USERPROFILE%\Desktop`, `%PUBLIC%\Desktop`) `.lnk/.url` crawl (noise filters: uninstall/readme/license/help/docs...; obscure applet folders; depth>=2), hand-parsed MS-SHLLINK header (`is_app_lnk_bytes`: LinkCLSID 00021401-0000-0000-C000-000000000046, flags HasLinkInfo/HasIDList, target extension check) so **no COM is used for app scanning**, plus 16 builtin tools (wt, cmd, powershell, notepad, calc, taskmgr, control, ms-settings:, regedit, mspaint, snippingtool, ... with CN keywords). Per-app pinyin initials/full strings precomputed.
- `elevation.rs`: token elevation query + `runas` relaunch.
- `service_ipc.rs`: client (above) + install helpers + update detection.
- `bin/velofiles_index_service.rs` (873 lines; Windows-only): flags `--install`, `--uninstall`, `--console`, none => SCM service. `SharedService` holds `RwLock<Corpus{volumes,state,scan_ms,usn_watching,error}>`, standby/light-sleep logic (`IDLE_STANDBY_MS = 20_000` no heartbeat => free corpus to ~3-5 MB; `LIGHT_SLEEP_IDLE_MS = 15_000` no search or UI-idle => pause USN polling + `SetProcessWorkingSetSize(-1,-1)`), per-drive scan threads (`trigger_scan`, `std::thread::scope`), after the initial scan the scan thread loops polling USN every 1.5 s (light sleep: sets `usn_needs_catchup` and sleeps 2 s; catch-up is executed right before the next `Search`, and on `SetIdle{false}` via `svc-usn-prewake`), one `svc-watch-<drive>` thread per non-NTFS drive running `ReadDirectoryChangesW` and calling `upsert_relative_path`/`remove_relative_path`, a 3 s `svc-idle-watchdog` thread, `PIPE_ACCEPTOR_WORKERS = 4` acceptor loops (the calling thread + 3 spawned) each looping `CreateNamedPipeW` + `ConnectNamedPipe` and spawning a `svc-pipe-worker` thread per client (read one line, handle, write one line, `FlushFileBuffers`, `DisconnectNamedPipe`). `install_self`: stop+delete legacy `NshIndexService`, `sc stop`, copy exe to `%ProgramData%\VeloFiles\` (retry <=40 x 150 ms), `sc delete`, `sc create VeloFilesIndexService binPath= <path> start= auto DisplayName= "VeloFiles Index Service"`, `sc description`, `sc failure reset= 86400 actions= restart/5000/restart/15000/""/0`, `sc start`. `uninstall_self`: stop, delete, remove exe + empty dir, delete legacy.

## 4. OS APIs used (exhaustive)

**UI process (`quick_search` lib):**
- kernel32: `GetLogicalDriveStringsW`, `GetDriveTypeW` (DRIVE_FIXED=3), `GetVolumeInformationW` (fs name), `CreateFileW` (volume `\\.\X:` GENERIC_READ 0x80000000, share RWD, OPEN_EXISTING, attrs 0; dir handle for ReadDirectoryChangesW with FILE_LIST_DIRECTORY|BACKUP_SEMANTICS), `DeviceIoControl` with `FSCTL_QUERY_USN_JOURNAL 0x000900F4`, `FSCTL_ENUM_USN_DATA 0x000900B3`, `FSCTL_READ_USN_JOURNAL 0x000900BB`; structs `MFT_ENUM_DATA_V0 {u64 StartFileReferenceNumber; i64 LowUsn; i64 HighUsn}`, `USN_JOURNAL_DATA_V0 {u64 UsnJournalID; i64 FirstUsn,NextUsn,LowestValidUsn,MaxUsn; u64 MaximumSize,AllocationDelta}`, `READ_USN_JOURNAL_DATA_V0 {i64 StartUsn; u32 ReasonMask,ReturnOnlyOnClose; u64 Timeout,BytesToWaitFor,UsnJournalID}`, `USN_RECORD_V2 {u32 RecordLength; u16 Major,Minor; u64 FileReferenceNumber,ParentFileReferenceNumber; i64 Usn,TimeStamp; u32 Reason,SourceInfo,SecurityId,FileAttributes; u16 FileNameLength,FileNameOffset; u16 FileName[]}`, `USN_REASON_FILE_CREATE 0x100, FILE_DELETE 0x200, RENAME_OLD_NAME 0x1000, RENAME_NEW_NAME 0x2000, CLOSE 0x80000000`, `FILE_ATTRIBUTE_DIRECTORY 0x10`. `ReadDirectoryChangesW` + `FILE_NOTIFY_INFORMATION`, `FILE_ACTION_ADDED/REMOVED/RENAMED_OLD_NAME/RENAMED_NEW_NAME`.
- advapi32: `OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY)`, `GetTokenInformation(TokenElevation = 20)` with `TOKEN_ELEVATION {u32 TokenIsElevated}`.
- shell32: `ShellExecuteW(NULL, "runas", file, args, NULL, SW_SHOWNORMAL / SW_HIDE)`.
- Named pipe client: `WaitNamedPipeW`, `CreateFileW(\\.\pipe\velofiles-index-v1, GENERIC_READ|GENERIC_WRITE, FILE_SHARE_NONE, FILE_FLAG_OVERLAPPED)`, `CreateEventW`, `ResetEvent`, `ReadFile`/`WriteFile` with `OVERLAPPED`, `WaitForSingleObject`, `GetOverlappedResult`, `CancelIoEx`, `GetLastError` (997 ERROR_IO_PENDING), `CloseHandle`.
- Process spawn: `cmd /C start "" <target>` with `CREATE_NO_WINDOW`.
- Env vars: `ProgramData`, `APPDATA`, `USERPROFILE`, `PUBLIC`.
- No COM, no WinRT, no registry in the UI process.

**Service process (`VeloFilesIndexService.exe`):**
- Everything the UI process uses for NTFS/USN/ReadDirectoryChangesW plus:
- advapi32 SCM: `StartServiceCtrlDispatcherW(SERVICE_TABLE_ENTRYW[{name, service_main},{NULL,NULL}])`, `RegisterServiceCtrlHandlerExW`, `SetServiceStatus` (`SERVICE_WIN32_OWN_PROCESS 0x10`, states START_PENDING/RUNNING/STOP_PENDING/STOPPED, controls STOP|SHUTDOWN accepted, INTERROGATE handled, checkpoint/wait hint), handler signature `DWORD WINAPI Handler(DWORD ctrl, DWORD evt, LPVOID data, LPVOID ctx)`.
- Named pipe server: `CreateNamedPipeW(PIPE_ACCESS_DUPLEX, PIPE_TYPE_BYTE|PIPE_READMODE_BYTE|PIPE_WAIT|PIPE_REJECT_REMOTE_CLIENTS, PIPE_UNLIMITED_INSTANCES, out 65536, in 16384, timeout 0, SECURITY_ATTRIBUTES)`, `ConnectNamedPipe` (ERROR_PIPE_CONNECTED 535 is success), `DisconnectNamedPipe`, `FlushFileBuffers`, `ConvertStringSecurityDescriptorToSecurityDescriptorW(SDDL_REVISION_1, "D:(A;;GRGW;;;AU)(A;;GA;;;SY)(A;;GA;;;BA)")`, `LocalFree`.
- `SetProcessWorkingSetSize(GetCurrentProcess(), (SIZE_T)-1, (SIZE_T)-1)`.
- Process spawn of `sc.exe` (`stop|delete|create|description|failure|start`, CREATE_NO_WINDOW). The Zig port may instead call SCM directly (advapi32: `OpenSCManagerW`, `CreateServiceW(SERVICE_WIN32_OWN_PROCESS, SERVICE_AUTO_START, SERVICE_ERROR_NORMAL)`, `ChangeServiceConfig2W(SERVICE_CONFIG_DESCRIPTION / SERVICE_CONFIG_FAILURE_ACTIONS)`, `StartServiceW`, `ControlService(SERVICE_CONTROL_STOP)`, `DeleteService`, `QueryServiceStatus`) which also removes the sleeps/retries; behavior must remain: legacy service cleanup, copy to ProgramData, auto-start, restart-on-failure 5 s/15 s.
- File copy `fs::copy` -> `CopyFileExW`.

## 5. Crate dependencies
| Crate | Use | Zig replacement |
|---|---|---|
| `nsh-core` 0.9.0 | bindings | myzig |
| `pinyin` 0.10 | hanzi -> pinyin initials / full pinyin (`ToPinyin`, `.plain()`) for app names and file names (CJK ranges 4E00-9FFF, 3400-4DBF, F900-FAFF) | **Hard gap (data).** Generate a static table once offline from Unicode Unihan `kMandarin`/`kHanyuPinyin` (take first reading, strip tone): initials table = 1 byte per codepoint (~21 KB for 20,902 CJK-unified chars, `comptime` embed via `@embedFile`); full pinyin table = ~60-80 KB packed (syllable id u16 + 410-entry syllable string table). Polyphonic chars: crate uses the most common reading; keep first Unihan reading. Windows-built-in alternative for initials only: `CompareStringEx` zh-CN pinyin collation against 23 boundary hanzi (fragile; not recommended) |
| `serde` + `serde_json` | pipe protocol JSON + `ShellMenuItem` | `std.json` (parse into tagged structs / write with `std.json.Stringify`) |
| `windows` 0.58 (`Win32_Foundation, Security, Security_Authorization, Storage_FileSystem, System_IO, System_Ioctl, System_Memory, System_Pipes, System_Services, System_Threading, UI_Shell, UI_WindowsAndMessaging`) | all Win32 above | hand-written `extern "kernel32"/"advapi32"/"shell32"` decls + struct defs (`std.os.windows` already has many; GetProcAddress not required, all are import-lib linkable) |
| build.rs | extracts `"version"` from `nsh.json` into `VELOFILES_APP_VERSION` | `build.zig` reads `nsh.json` (std.json at build time) and passes via `b.addOptions()` |

## 6. TSX call sites
| TS method | Prod call sites (file: count) | Total prod | Test refs |
|---|---|---|---|
| `status` | store/launcher.ts: 5 | 5 | 0 |
| `statusAsync` | store/launcher.ts: 3, store/tabsDiskTree.ts: 2 | 5 | 0 |
| `startIndex` | store/launcher.ts: 4, store/tabsDiskTree.ts: 2 | 6 | 0 |
| `stopIndex` | store/launcher.ts: 1 | 1 | 0 |
| `setIdle` | store/launcher.ts: 1 | 1 | 0 |
| `search` | store/launcher.ts: 2 | 2 | 0 |
| `searchAsync` | store/launcher.ts: 1, store/tabsDiskTree.ts: 2 | 3 | 0 |
| `launchApp` | store/launcher.ts: 1 | 1 | 0 |
| `recordUsage` | store/launcher.ts: 1 | 1 | 0 |
| `hydrateMru` | store/launcher.ts: 1 | 1 | 0 |
| `isElevated` | - (UI reads `IndexStatus.isElevated` instead; native call UNUSED) | 0 | 0 |
| `relaunchAsAdmin` | store/launcher.ts: 1 | 1 | 0 |
| `installService` | store/launcher.ts: 1 | 1 | 0 |
| `uninstallService` | store/launcher.ts: 1 | 1 | 0 |

Total prod call sites: 29. Files importing `"quick-search"` (value or type imports, non-test): 2.

Importers: store/launcher.ts, store/tabsDiskTree.ts

`store/launcher.ts` owns the full lifecycle (status poll timers 
`statusPollTimer`, query debounce, MRU persistence, service install prompts). `store/tabsDiskTree.ts` uses `statusAsync/startIndex/searchAsync` for in-tab file search.

## 7. Porting notes / risks
- Highest-risk pieces: (a) USN/MFT enumeration correctness and performance (FRN parent resolution, 2M+ entries, rename/delete tombstones), (b) shipping a second Windows service exe from the same build (shared `svc_runtime` module: `index`, `matcher`, `ntfs`, `volume`, `service_ipc` types), (c) pinyin data generation.
- Admin-only: raw volume open needs elevation or the service; the non-elevated path never needs `FSCTL_*`. Test matrix must cover all three modes (`service`, `ntfs-mft`, `fallback`).
- Pipe server must use the SDDL above (Authenticated Users read/write) and `PIPE_REJECT_REMOTE_CLIENTS`; a wrong DACL silently breaks non-elevated clients.
- `launchApp` via `cmd /C start` can be replaced by `ShellExecuteExW` (verb NULL) to avoid a cmd.exe spawn; keep `ms-settings:` support.
- Search hot loop must stay allocation-free (borrowed slices of the name arena, ASCII-fast case-insensitive compare).
