# Backend contract: `disk-tree` (ext/disk-tree)

Source: `/home/user/velofiles-ref/ext/disk-tree/src` (~3.0k LOC, 4 files: `lib.rs`, `scanner.rs`, `tree.rs`, `types.rs`). TSX module `"disk-tree"`, class `DiskTree`. See the binding conventions in `backend-git.md` section 0 (all methods here are **sync**; no async variants; no pushed events; progress is polled).

## 1. Exported API

### 1.1 Methods (static on `DiskTree`)
| Method | Params | Returns | Semantics |
|---|---|---|---|
| `cpuCount()` | - | `u32` | `available_parallelism()`, min 1 (fallback 4) |
| `startScan(rootPath: string, includeHidden: bool, apparentSize: bool, workers: u32)` | `workers=0` => auto `clamp(cpus/4, 2, 4)`; else `clamp(workers,1,cpus)` | `u32 scanId` (throws `"Root path cannot be empty."`) | non-blocking; spawns a coordinator thread + worker pool. Prunes old finished scans first (max 6 retained, 30 min idle TTL) |
| `cancelScan(scanId)` | | void | sets cancel flag, frees arena immediately |
| `releaseScan(scanId)` | | void | cancel + remove from registry |
| `cancelAll()` | | void | cancel + release all scans |
| `pruneIdleScans(maxIdleSecs: u64)` | | `u32` evicted | evicts finished/cancelled/errored scans untouched for >= `maxIdleSecs`; compacts process heap |
| `pollStatus(scanId)` | | `ScanProgress` | never throws; unknown id => `{state:"error", error:"Scan session was not found."}`; touches idle clock |
| `inspectNode(scanId, nodePath, maxChildren: u32, treemapDepth: u32, treemapLimit: u32, metric: string, sortBy: string)` | clamps: maxChildren 1..500, treemapDepth 1..3, treemapLimit 10..300. `metric`: `"size"` (default) or `"files"`. `sortBy`: `"metric"` (default), `"oldest"`, `"newest"`. Empty `nodePath` or a removed node => scan root | `DiskNodeView` | throws `"Scan session was not found."`, `"Scan results are not ready yet."` (not finished), `"Path “X” is not in this scan."` |
| `searchFiles(scanId, nodePath, query: string, category: string, limit: u32)` | limit clamp 1..200; `query` trimmed, leading `*` stripped, case-insensitive substring on file name **or any ancestor dir name** under `nodePath`; `category` one of `media|code|archive|document|app|other` (empty = any) | `DiskSearchResult` | throws `"Scanned path not found: X"` |
| `removePath(scanId, targetPath)` | | `bool` | removes node from in-memory tree after the UI deleted it; updates ancestor sizes/counts/category totals; `false` for root/unknown/already removed |

### 1.2 Structs (all numeric byte/count fields are `f64` in JS)
- `ScanProgress { scanId: u32, state: "scanning"|"done"|"cancelled"|"error", rootPath: string, scannedFiles: f64, scannedDirs: f64, scannedBytes: f64, skippedErrors: f64, elapsedMs: f64, error?: string|null }`
- `DiskBreadcrumb { path, name, totalBytes: f64 }`
- `DiskChildItem { path, name, isDir: bool, size: f64, fileCount: f64, dirCount: f64, shareOfParent: f64, shareOfRoot: f64, category: string ("folder"|"media"|"code"|"archive"|"document"|"app"|"other"), modifiedSecs: f64 }`
- `TreemapItem { id, parent (""=top level), name, path, drillPath (""=not drillable), value: f64 (leaf weight; 0 on groups), totalBytes: f64, isDir: bool, category, fileCount: f64, isOther: bool (synthetic "Other (N items)" bucket), modifiedSecs: f64 }` - flat stratified rows for the TSX `<Treemap>`; parent ids must reference an existing row id; ids unique.
- `CategoryBreakdown { category, label ("Folders"|"Media"|"Code"|"Archives"|"Documents"|"Apps & Binaries"|"Other"), bytes: f64, fileCount: f64, share: f64 }`
- `LargestFileItem { path, name, parentPath, size: f64, category, modifiedSecs: f64 }`
- `CrowdedFolderItem { path, name, parentPath, directFiles: f64, totalFiles: f64, size: f64, modifiedSecs: f64 }`
- `DiskNodeView { scanId: u32, path, name, totalBytes: f64, fileCount: f64, dirCount: f64, shareOfRoot: f64, breadcrumbs: DiskBreadcrumb[], children: DiskChildItem[], totalChildrenCount: u32, treemapNodes: TreemapItem[], categories: CategoryBreakdown[], largestFiles: LargestFileItem[] (top 25), crowdedFolders: CrowdedFolderItem[] (top 25) }`
- `DiskSearchResult { items: LargestFileItem[] (largest-first, <= limit), totalMatches: f64, totalBytes: f64 }`

### 1.3 Behavioral details the port must reproduce
- Category by lowercase extension (`classify_category`): media = mp4 mkv mov avi webm wmv m4v flv mp3 wav flac aac m4a ogg opus wma png jpg jpeg gif webp bmp svg ico heic avif tif tiff raw psd; code = rs ts tsx js jsx mjs cjs py go c cc cpp h hpp java cs swift kt rb php json toml yaml yml xml html css scss sql sh ps1 bat cmd lock wasm; archive = zip 7z rar tar gz tgz bz2 xz zst iso cab vhd vhdx vmdk 3mf; document = pdf doc docx xls xlsx ppt pptx md txt rtf csv tsv epub log odt; app = exe msi dll sys so dylib app pdb lib rlib bin; else other. Directories are category `folder`.
- Scan skips symlinks and reparse points entirely (not counted), skips hidden when `includeHidden=false` (name starts with `.` or `FILE_ATTRIBUTE_HIDDEN`), counts unreadable dirs/entries into `skippedErrors`.
- File size: `apparentSize` => `meta.len()`; else on Windows: recall-on-open/data-access attrs (0x40000/0x400000) => 0; len 0 => 0; sparse (0x200) or compressed (0x800) => `GetCompressedFileSizeW`; otherwise `len` rounded up to 4096.
- Treemap build: depth 1..3, max 6 groups and 3 sub-groups per group, group threshold 6% / sub-group 10% of focused weight, remainder collapsed into `isOther` tiles; `metric:"files"` weights by file count. Exact grouping heuristic lives in `tree.rs::build_treemap_nodes` (lines ~915-1180); port line-by-line; invariants asserted by tests: unique ids, parents exist, sum of leaf `value` = total.
- `children` ordering: size metric = size desc; files metric = fileCount desc then size; oldest/newest = by `modifiedSecs`; tie-break name.
- Windows path normalization: `/`->`\`, strip trailing `\` (keep `C:\`), segment matching case-insensitive.

## 2. Internal architecture
- `scanner.rs`: global `Mutex<HashMap<u32, Arc<ScanJob>>>` registry (ids from 1). `ScanJob` = atomics (`scanned_files/dirs/bytes`, `skipped_errors`, `cancel`, `last_accessed_ms`) + `Mutex<ScanLifecycle>` + `Mutex<Option<DiskArena>>`. `start_scan` spawns a coordinator thread -> `run_scan_worker`: shared `(Mutex<WorkQueue{VecDeque<(node_id, PathBuf)>, active_workers, finished}>, Condvar)`; N worker threads pop a directory, enumerate with `fs::read_dir` + `symlink_metadata`, then lock the shared `Mutex<DiskArena>` to `add_node` children and push subdirs back to the queue (BFS-ish work sharing). Termination when queue empty and `active_workers == 0`. On finish: `arena.finalize()` (CSR build + bottom-up aggregation) and the arena is parked in the job. Cancelled => arena dropped. `compact_process_heap` (`GetProcessHeap` + `HeapCompact`) after big frees.
- Retention: `MAX_RETAINED_SCANS = 6` (oldest finished evicted on `start_scan`), `DEFAULT_IDLE_TTL_MS = 30 min`, `pruneIdleScans` driven by TS idle timer in `app/AppRuntime.ts`.
- `tree.rs`: `DiskArena` = compact CSR arena (`names` string pool, `nodes: Vec<ArenaNode{parent,name_off,name_len,dir_idx,size,modified_secs,cat_idx,removed}>`, `dirs: Vec<DirMeta{file_count,dir_count,direct_files,max_direct_files,max_file_size,cat_bytes[6],cat_counts[6],children_start,children_len}>`, `children: Vec<u32>`). Children sorted size-desc after `finalize`. `inspect_node`, `search_files` (heap-bounded top-K with `BinaryHeap<Reverse<(size,id)>>` and category-count pruning), `remove_path` (lazy `removed` flag + ancestor delta propagation). Designed for millions of nodes; port with `std.ArrayList` of structs and a `std.PriorityQueue`.
- No timers/watchers; TS drives all polling (`DiskTreeView.tsx` polls `pollStatus`, tab store releases scans).

## 3. OS APIs used
- kernel32: `GetCompressedFileSizeW(path, &high)` + `GetLastError` (sparse/compressed files), `GetProcessHeap`, `HeapCompact(heap, 0)`.
- File enumeration/attributes: whatever `std::fs::read_dir`, `symlink_metadata` map to: `FindFirstFileExW`/`NtQueryDirectoryFile`, `GetFileAttributesExW`/`GetFileInformationByHandle`. Needed attributes: `FILE_ATTRIBUTE_REPARSE_POINT 0x400`, `HIDDEN 0x2`, `SPARSE_FILE 0x200`, `COMPRESSED 0x800`, `RECALL_ON_OPEN 0x40000`, `RECALL_ON_DATA_ACCESS 0x400000`; last-write FILETIME -> unix secs.
- `GetSystemInfo` / `std.Thread.getCpuCount` for `cpuCount`.
- No COM, registry, WinRT, pipes, services.

## 4. Crate dependencies
| Crate | Use | Zig replacement |
|---|---|---|
| `nsh-core` 0.9.0 | bindings | myzig binding layer |
| (std only) | threads, `Mutex`, `Condvar`, `BinaryHeap`, `fs` | `std.Thread`, `std.Thread.Condition`, `std.PriorityQueue`, `std.fs`/direct `FindFirstFileExW` (use `FIND_FIRST_EX_LARGE_FETCH` + `FindExInfoBasic` for scan speed) |
No hard gaps. Performance note: use `FindFirstFileExW` (gives size + attributes + mtime in one call) rather than per-entry `GetFileAttributesEx` to avoid the Rust code's extra `symlink_metadata` stat per entry.

## 5. TSX call sites
| TS method | Prod call sites (file: count) | Total prod | Test refs |
|---|---|---|---|
| `cpuCount` | components/DiskTreeView.tsx: 1, components/SettingsView.tsx: 1 | 2 | 0 |
| `startScan` | components/DiskTreeView.tsx: 1 | 1 | 0 |
| `cancelScan` | components/DiskTreeView.tsx: 1 | 1 | 0 |
| `releaseScan` | store/tabsDiskTree.ts: 4 | 4 | 0 |
| `cancelAll` | store/tabs.ts: 2 | 2 | 1 |
| `pruneIdleScans` | app/AppRuntime.ts: 1 | 1 | 0 |
| `pollStatus` | components/DiskTreeView.tsx: 2 | 2 | 0 |
| `inspectNode` | components/DiskTreeView.tsx: 1 | 1 | 0 |
| `searchFiles` | components/DiskTreeView.tsx: 1 | 1 | 0 |
| `removePath` | components/DiskTreeView.tsx: 1 | 1 | 0 |

Total prod call sites: 16. Files importing `"disk-tree"` (value or type imports, non-test): 9.

Importers: app/AppRuntime.ts, components/DiskTreeView.tsx, components/SettingsView.tsx, components/disk-tree/DiskTreeControlsBar.tsx, components/disk-tree/DiskTreeRows.tsx, components/disk-tree/DiskTreeTreemapPanel.tsx, components/disk-tree/diskTreeHelpers.ts, store/tabs.ts, store/tabsDiskTree.ts

Type-only imports (`TreemapItem`, `DiskNodeView`, `CrowdedFolderItem`, `DiskChildItem`, `LargestFileItem`) are in `components/disk-tree/*`. `store/tabsDiskTree.ts` additionally uses `QuickSearch` (see backend-quick-search.md) for the disk-tree view's file search.

## 6. Porting notes / risks
- Self-contained and pure computation: port first after `git`. Biggest effort is the treemap stratification in `tree.rs` (~400 lines of heuristics); copy the algorithm and the existing unit tests (`lib.rs` tests assert exact totals, children order, treemap invariants, large-tree 500x50 performance).
- Numbers cross the boundary as f64: keep u64 internally, convert at the edge.
- Memory: millions of nodes => keep the CSR arena layout; avoid per-node allocations.
