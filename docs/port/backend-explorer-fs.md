# Backend port notes: explorer-fs

Source: /home/user/velofiles-ref/ext/explorer-fs (~8.9k LOC Rust). One `#[module]` class `FileSystem`, 58 pub fns in lib.rs. Binding conventions (sync vs async, Result throws string, Option is null, u64 as f64, camelCase) are in backend-git.md section 0. There are NO pushed events: every long operation is a job id plus a `poll*` method driven by TS timers (transfer 40 ms, archive 40 ms, delete 40 ms, folder-size 50 ms), and the directory watcher is a `takeDirChanges()` drain.

## 1. API contract

### 1.1 Types (all camelCase on the TS side)
| Type | Fields |
|---|---|
| FileKind (string union) | folder, image, code, document, archive, audio, video, executable, file |
| FileEntry | name, path, isDir, isHidden, size (f64), modifiedMs (f64), extension, kind |
| DirListing | path, entries: FileEntry[] |
| PathSegment | label, path |
| QuickAccessItem | id, label, path |
| TransferPair | from, to |
| TransferKind | copy, move |
| ConflictPolicy | keepBoth, overwrite, skip |
| TransferResult | completed: TransferPair[], error? |
| TransferPlanItem | source, policy |
| TransferJobState | running, paused, done, cancelled, error |
| TransferJobProgress | jobId, state, totalBytes, transferredBytes, totalItems, processedItems, currentName, completed: TransferPair[], overwrittenDestinations: string[], skippedCount, error? |
| DeleteJobProgress | jobId, state, totalItems, processedItems, totalBytes, deletedBytes, currentName, removedTopLevel: string[], error? |
| ArchiveJobKind | compress, extract |
| ArchiveJobProgress | jobId, kind, state, totalBytes, processedBytes, totalItems, processedItems, currentName, outputPath?, error? |
| ArchiveFormat | zip, sevenZ, tar, tarGz, tarXz |
| FolderSizeEntry | path, bytes, fileCount |
| FolderSizeJobProgress | jobId, done, cancelled, totalFolders, completedFolders, newlyCompleted: FolderSizeEntry[] (drained on each poll) |
| ExtractConflictItem | relativePath, source: FileEntry, existing: FileEntry |
| ExtractConflictRule | relativePath, policy: ConflictPolicy |
| EntryProperties | name, path, parentPath, isDir, isReadonly, isHidden, totalBytes, fileCount, folderCount, createdMs, modifiedMs |

Delete/Archive job `state` strings reuse the TransferJobState set (paused only for transfer).

### 1.2 Methods
Legend: S = sync (blocks UI thread), A = async (Promise, worker thread), J = job start (sync call that spawns a worker and returns an id).

| Method | Params | Returns | Kind |
|---|---|---|---|
| homeDir | - | string | S |
| currentDir | - | string | S |
| quickAccess | - | QuickAccessItem[] | S |
| listDir | path: string, showHidden: bool | DirListing | A |
| statEntries | paths: string[] | FileEntry[] | A |
| parentDir | path | string or null | S |
| pathSegments | path | PathSegment[] | S |
| createDir | parent, name | string (new path) | S |
| createFile | parent, name | string | S |
| writeTextFile | path, content | void | S |
| renameEntry | path, newName | string (new path) | S |
| deleteEntries | paths | u32 count | S |
| deleteEntriesAsync | paths | u32 | A |
| copyEntries / moveEntries | sources, destDir | string[] | S |
| copyEntriesDetailed / moveEntriesDetailed | sources, destDir | TransferPair[] | S |
| transferEntries | items: TransferPlanItem[], destDir, kind | TransferResult | S |
| transferEntriesAsync | same | TransferResult | A |
| transferEntryWithPolicy | source, destDir, kind, policy | TransferPair or null | S |
| moveExact / moveExactAsync | from, to | void | S / A |
| startTransferJob | items: TransferPlanItem[], destDir, kind | jobId (u32) | J |
| pollTransferJob | jobId | TransferJobProgress or null | S |
| pauseTransferJob / resumeTransferJob / cancelTransferJob / releaseTransferJob | jobId | void | S |
| cancelAllTransferJobs | - | void | S |
| isSupportedArchive | path | bool | S |
| compressEntries | sources, destDir, format, archiveName?, password? | string (output path) | A |
| compressToZip | sources, destDir, archiveName? | string | S |
| startCompressJob | sources, destDir, format, archiveName?, password? | jobId | J |
| extractArchive | archivePath, destDir, intoSubfolder: bool, password? | string (dest) | A |
| inspectExtractConflicts | archivePath, destDir, password? | ExtractConflictItem[] | A |
| startExtractJob | archivePath, destDir, intoSubfolder, password? | jobId | J |
| startExtractJobWithConflicts | archivePath, destDir, intoSubfolder, conflictRules: ExtractConflictRule[], defaultPolicy, password? | jobId | J |
| pollArchiveJob / cancelArchiveJob / releaseArchiveJob / cancelAllArchiveJobs | jobId | ArchiveJobProgress or void | S |
| listArchiveDir | archivePath, innerDir, password? | DirListing (path is `archive://<archivePath>` or `archive://<archivePath>\|<prefix>`) | A |
| extractArchiveEntries | archivePath, entryPaths, destDir, password? | string[] extracted paths | A |
| startDeleteJob | paths | jobId | J |
| pollDeleteJob / cancelDeleteJob / releaseDeleteJob / cancelAllDeleteJobs | jobId | DeleteJobProgress or void | S |
| inspectProperties | path | EntryProperties | A |
| computeSha256 | path | string (lowercase hex) | A |
| startFolderSizeJob | paths | jobId | J |
| pollFolderSizeJob / cancelFolderSizeJob / releaseFolderSizeJob / cancelAllFolderSizeJobs | jobId | FolderSizeJobProgress or void | S |
| setWatchedDirs | paths: string[] | void | S |
| takeDirChanges | - | string[] (dirs that changed since last take) | S |
| stopAllWatchers | - | void | S |

Not exported but called internally: `unwatch_under(paths)` (from delete paths).

### 1.3 Semantics worth keeping byte-exact
- Archive virtual path: `archive://<archivePath>|<relative>` (src/archivePath.ts: ARCHIVE_VIEW_PREFIX `archive://`, ARCHIVE_PATH_SEP `|`).
- Error tags: `ARCHIVE_PASSWORD_REQUIRED:` and `ARCHIVE_INVALID_PASSWORD:` prefixes (matched in i18n.ts and store/archivePasswords.ts).
- listDir hides entries with FILE_ATTRIBUTE_HIDDEN and SYSTEM both set (0x2 and 0x4). isHidden = name starts with `.` or HIDDEN attribute.
- quickAccess: home plus Desktop, Downloads, Documents, Pictures, Music, Videos when they exist. Home = %USERPROFILE%, else HOME, else cwd.
- Unique naming: `stem - Copy.ext`, then `stem - Copy (2).ext`; extensionless `name - Copy`, `name - Copy (n)`.
- validate_entry_name: trims; rejects empty, `.` / `..`, any of `/ \ NUL`, any of `: * ? " < > |` or control chars below 0x20, trailing space or period, reserved device names (CON PRN AUX NUL COM1-9 LPT1-9, stem before first dot, case-insensitive). Messages use curly quotes, e.g. `“x” already exists.`
- Overwrite policy: rename the existing target to `.velofiles_replace_tmp_<nanos>_<seq>` in dest dir, perform transfer, delete backup on success, restore on failure. Same-path overwrite is an error. Folder into itself is an error (`Cannot transfer a folder into itself.`).
- is_supported_archive extensions: .zip .3mf .7z .tar .tar.gz .tgz .gz .tar.bz2 .tbz2 .tar.xz .txz .tar.zst .tzst .rar. Plain `.gz` extracts to a single file.
- Archive output name: strip the format extension from user name, reject `/ \ NUL`, uniquify with unique_archive_path.

## 2. Internal architecture
- lib.rs: module shell; every fn delegates. Async fns run through nsh `blocking()`.
- list.rs / ops.rs: listDir via std::fs::read_dir with per-entry metadata; kind classification by extension; copy_recursive; move = fs::rename with fallback copy+delete on cross-device; delete_entries and create/rename helpers; unique-name helpers.
- transfer_job.rs: thread per job in a global registry (id to Arc state). Chunked copy, CHUNK_SIZE 256 KiB; pause via Mutex<bool> + Condvar; cancel flag. Pre-scan computes total bytes/items. Parallel file copy when at least 4 tasks and (at least 16 files or at least 4 MiB), up to 6 workers. Move first tries rename, falls back on CrossesDevices. Progress via atomics plus a Mutex for completed pairs.
- delete_job.rs: thread per job; paths of at least 240 chars are prefixed `\\?\`; parallel leaf deletion when at least 64 leaves, max 8 workers, batch 16; current-name updates throttled to 40 ms; clears readonly attribute before delete; symlinks/junctions removed with remove_dir (never followed); calls unwatch_under first.
- folder_size_job.rs: thread per job, recursive walk with cancel flag, pushes FolderSizeEntry results into a drained vector.
- archive/*: ARCHIVE_CHUNK_SIZE 128 KiB; browse.rs builds virtual listings per format; zip entry names decoded UTF-8, then GB18030, Big5, Shift-JIS, finally lossy; safe_zip_rel_path blocks `..`, root, prefix, NUL (zip-slip guard); extraction goes to a staging dir then merge_staged_dir applies conflict rules; ZIP parallel extract when at least 4 tasks and (at least 32 files or at least 4 MiB), max 8 workers; 7z extraction prefers the native 7z CLI when archive is at least 4 MiB (NATIVE_7Z_MIN_BYTES) else pure Rust; RAR via unrar crate; compress: zip Deflate (optional AES-256), 7z LZMA2 level 6 (multithread when at least 512 KiB; with password AES encoder and encrypted header), tar, tar.gz, tar.xz (multithreaded xz writer, 4 MiB blocks, preset 6).
- watch.rs: non-recursive directory watcher per watched dir (limit by set passed from TS), a dedicated thread per dir. Dirty set plus a change-sequence counter; takeDirChanges is lock-free when the sequence is unchanged. Stop = SetEvent + CancelIoEx; thread joins offloaded to a throwaway thread so the UI never blocks.
- sha256: chunked read with sha2.

## 3. OS APIs
Almost everything is std::fs; the Zig port can use std.fs/std.Io on Windows for these, or call kernel32 directly.
- Hand-declared kernel32 in watch.rs: CreateFileW (FILE_LIST_DIRECTORY, share all, FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OVERLAPPED), CreateEventW, SetEvent, ResetEvent, CloseHandle, CancelIoEx, ReadDirectoryChangesW (bWatchSubtree = FALSE, 16 KiB buffer, filter FILE_NOTIFY_CHANGE_FILE_NAME|DIR_NAME|ATTRIBUTES|SIZE|LAST_WRITE = 0x1|0x2|0x4|0x8|0x10, overlapped), GetOverlappedResult, WaitForMultipleObjects (change event plus stop event). SetFileAttributesW appears in tests only.
- Implied by std::fs (port must call or use std equivalents): CreateFileW, ReadFile, WriteFile, CopyFile semantic (manual chunk copy is used for jobs), MoveFileExW, DeleteFileW, RemoveDirectoryW, FindFirstFileExW/FindNextFileW (read_dir), GetFileAttributesExW / GetFileInformationByHandle (metadata), SetFileAttributesW (readonly clear), GetFinalPathNameByHandleW (canonicalize), CreateDirectoryW, DeviceIoControl FSCTL_GET_REPARSE_POINT (symlink detection).
- 7z.exe spawn: search `C:\Program Files\7-Zip\7z.exe`, `C:\Program Files (x86)\7-Zip\7z.exe`, then PATH; args `x -y -mmt=on -bsp1 -bso0 -o<dest> -p<pw> -- <src>`; CREATE_NO_WINDOW 0x08000000; stdout parsed for percent progress.
- Env: USERPROFILE, HOME. No COM, no registry.

## 4. Crate dependencies
| Crate | Use | Zig replacement | Gap? |
|---|---|---|---|
| nsh-core 0.9.0 | module binding | myzig | no |
| zip 2 (deflate-flate2, aes-crypto) | zip read/write, AES-256 | hand-written zip reader/writer on std.compress.flate; ZipCrypto (trivial) and WinZip AES (std.crypto: PBKDF2-HMAC-SHA1, AES-CTR with little-endian counter, HMAC-SHA1 auth) | medium: deflate writer quality, zip64, AES by hand |
| tar 0.4 | tar read/write | std.tar (reader) plus a small hand-written writer (ustar + pax long names) | low |
| flate2 1 (zlib-rs) | gzip | std.compress.flate (gzip container); compression side needs std compressor | low |
| bzip2-rs 0.1 | bzip2 decode (tar.bz2) | none in std. HARD GAP: hand-write decoder (~400-500 lines: BWT inverse, MTF, Huffman, RLE) or shell out to System32\tar.exe (bsdtar, Windows 10 1803+) | HARD |
| lzma-rust2 0.26 | xz/lzma read and write incl. multithread | decode: std.compress.xz / std.compress.lzma; ENCODE: HARD GAP, no std encoder. Hand-write an LZMA/LZMA2 encoder, or degrade (xz with stored LZMA2 chunks, i.e. no compression) | HARD (encode) |
| ruzstd 0.7 | zstd decode (tar.zst) | std.compress.zstd decode | no |
| sevenz-rust2 0.27 | 7z read and write (LZMA2, deflate, AES, BCJ) | HARD GAP: hand-write container reader (signature header, encoded header, folders/coders, substreams), LZMA/LZMA2 via std.compress.lzma, BCJ/BCJ2/Delta filters, 7zAES (SHA-256 key derivation x 2^19, AES-256-CBC). Writer needs LZMA2 encoder or Copy coder. Fallback: shell out to 7z.exe when installed (already done for large archives) | HARD |
| unrar-rs 0.16 (crypto-rust) | rar read (rar3/rar5, encrypted) | HARD GAP: no pure-Zig option reasonable. Options: System32\tar.exe (libarchive reads RAR3/5 but not all encrypted variants), installed 7z.exe, or defer RAR. Check unrar license terms before reimplementing; unrar-rs backend not inspected | HARD |
| encoding_rs 0.8 | zip name decoding GB18030/Big5/Shift-JIS | MultiByteToWideChar with code pages 54936, 950, 932 (kernel32) | low |
| sha2 0.10 | computeSha256 | std.crypto.hash.sha2.Sha256 | no |

Recommendation: build one shared Zig `archive` module used by explorer-fs and file-preview (same format set, same password error tags).

## 5. TSX call sites
Generated by grep of src/**, App.tsx (test files counted separately). Total importer files: 59 (including type-only imports).

| TS method | Prod call sites (file: count) | Total prod | Test refs |
|---|---|---|---|
| `homeDir` | components/FileListView.tsx: 2, components/sidebar/SidebarTreeSection.tsx: 1, store/prefs.ts: 1, store/tabsFactory.ts: 1, store/tabsHelpers.ts: 2, store/tabsSession.ts: 1 | 8 | 2 |
| `currentDir` | app/AppRuntime.ts: 1, store/tabsFactory.ts: 2 | 3 | 42 |
| `quickAccess` | store/prefs.ts: 3, store/tabsHelpers.ts: 2 | 5 | 1 |
| `listDir` | components/AddressBar.tsx: 1, components/FileColumnsView.tsx: 1, components/sidebar/SidebarTreeSection.tsx: 1, components/sidebar/SidebarWslSection.tsx: 1, store/tabsHelpers.ts: 1 | 5 | 28 |
| `statEntries` | store/actionsCore.ts: 1, store/actionsTransfer.ts: 1, store/shelf.ts: 1, store/tabsDiskTree.ts: 1, store/tabsHelpers.ts: 1, store/tabsSession.ts: 1 | 6 | 0 |
| `parentDir` | components/CommandBar.tsx: 1, components/DiskTreeView.tsx: 1, components/disk-tree/DiskTreeTreemapPanel.tsx: 1, components/file-list/ArchiveHeaderBanner.tsx: 1, components/file-list/FileDetailsList.tsx: 2, components/file-list/FileListContextMenus.tsx: 1, store/actionsArchive.ts: 5, store/actionsDelete.ts: 1, store/actionsHistory.ts: 3, store/actionsShell.ts: 3, store/actionsTransfer.ts: 3, store/dragDrop.ts: 2, store/launcher.ts: 1, store/shelf.ts: 1, store/tabsFactory.ts: 3, store/tabsHelpers.ts: 1 | 30 | 0 |
| `pathSegments` | components/FileColumnsView.tsx: 1, store/tabsHelpers.ts: 2 | 3 | 0 |
| `createDir` | store/actionsHistory.ts: 1 | 1 | 100 |
| `createFile` | store/actionsHistory.ts: 1 | 1 | 67 |
| `writeTextFile` | - (UNUSED by UI) | 0 | 20 |
| `renameEntry` | store/actionsHistory.ts: 8 | 8 | 3 |
| `deleteEntries` | - (UNUSED by UI) | 0 | 46 |
| `deleteEntriesAsync` | store/actionsHistory.ts: 1 | 1 | 0 |
| `copyEntries` | - (UNUSED by UI) | 0 | 5 |
| `copyEntriesDetailed` | - (UNUSED by UI) | 0 | 0 |
| `moveEntries` | - (UNUSED by UI) | 0 | 0 |
| `moveEntriesDetailed` | - (UNUSED by UI) | 0 | 0 |
| `transferEntries` | - (store/actionsTransfer.ts defines a same-named TS wrapper; native sync call UNUSED) | 0 | 3 |
| `transferEntriesAsync` | store/actionsHistory.ts: 1 | 1 | 0 |
| `transferEntryWithPolicy` | - (UNUSED by UI) | 0 | 0 |
| `startTransferJob` | store/actionsTransfer.ts: 1 | 1 | 1 |
| `pollTransferJob` | store/actionsTransfer.ts: 2 | 2 | 1 |
| `pauseTransferJob` | store/actionsCore.ts: 1 | 1 | 1 |
| `resumeTransferJob` | store/actionsCore.ts: 1 | 1 | 1 |
| `cancelTransferJob` | store/actionsCore.ts: 1 | 1 | 1 |
| `releaseTransferJob` | store/actionsTransfer.ts: 1 | 1 | 1 |
| `cancelAllTransferJobs` | store/actionsCore.ts: 1 | 1 | 0 |
| `moveExact` | - (UNUSED by UI) | 0 | 0 |
| `moveExactAsync` | store/actionsHistory.ts: 1 | 1 | 0 |
| `isSupportedArchive` | components/CommandBar.tsx: 1, components/file-list/FileListContextMenus.tsx: 1 | 2 | 0 |
| `compressEntries` | - (TS wrapper in store/actionsArchive.ts uses `startCompressJob`; native call UNUSED by UI) | 0 | 7 |
| `compressToZip` | - (TS wrapper only; native call UNUSED by UI) | 0 | 0 |
| `extractArchive` | - (UNUSED by UI) | 0 | 0 |
| `startCompressJob` | store/actionsArchive.ts: 1 | 1 | 0 |
| `inspectExtractConflicts` | store/actionsArchive.ts: 2 | 2 | 0 |
| `startExtractJob` | store/actionsArchive.ts: 1 | 1 | 0 |
| `startExtractJobWithConflicts` | store/actionsArchive.ts: 1 | 1 | 0 |
| `pollArchiveJob` | store/actionsArchive.ts: 4 | 4 | 0 |
| `cancelArchiveJob` | store/actionsCore.ts: 1 | 1 | 0 |
| `releaseArchiveJob` | store/actionsArchive.ts: 2 | 2 | 0 |
| `cancelAllArchiveJobs` | store/actionsCore.ts: 1 | 1 | 0 |
| `startDeleteJob` | store/actionsDelete.ts: 1 | 1 | 1 |
| `pollDeleteJob` | store/actionsDelete.ts: 2 | 2 | 1 |
| `cancelDeleteJob` | store/actionsCore.ts: 1 | 1 | 1 |
| `releaseDeleteJob` | store/actionsDelete.ts: 1 | 1 | 1 |
| `cancelAllDeleteJobs` | store/actionsCore.ts: 1 | 1 | 0 |
| `listArchiveDir` | store/tabsHelpers.ts: 1 | 1 | 0 |
| `extractArchiveEntries` | store/actionsArchive.ts: 1 | 1 | 0 |
| `inspectProperties` | app/AppRuntime.ts: 2, components/PropertiesDialog.tsx: 1, store/actionsShell.ts: 3, store/launcher.ts: 1 | 7 | 3 |
| `computeSha256` | components/PropertiesDialog.tsx: 1 | 1 | 0 |
| `startFolderSizeJob` | store/folderSizes.ts: 1 | 1 | 0 |
| `pollFolderSizeJob` | store/folderSizes.ts: 1 | 1 | 0 |
| `cancelFolderSizeJob` | - (UNUSED by UI) | 0 | 0 |
| `releaseFolderSizeJob` | store/folderSizes.ts: 1 | 1 | 0 |
| `cancelAllFolderSizeJobs` | store/folderSizes.ts: 1 | 1 | 0 |
| `setWatchedDirs` | store/directoryWatch.ts: 1 | 1 | 0 |
| `takeDirChanges` | store/directoryWatch.ts: 1 | 1 | 0 |
| `stopAllWatchers` | store/directoryWatch.ts: 1 | 1 | 0 |

Total prod call sites: 119. Files importing `"explorer-fs"` (value or type imports, non-test): 46.

Importers: app/AppRuntime.ts, archivePath.ts, batchRename.ts, components/AddressBar.tsx, components/BatchRenameDialog.tsx, components/CommandBar.tsx, components/DetailsPane.tsx, components/DiskTreeView.tsx, components/ExplorerDialogs.tsx, components/FileColumnsView.tsx, components/FileEntryIcon.tsx, components/FileListView.tsx, components/InlineRenameInput.tsx, components/PropertiesDialog.tsx, components/ShellContextMenu.tsx, components/TransferConflictDialog.tsx, components/disk-tree/DiskTreeTreemapPanel.tsx, components/file-list/ArchiveHeaderBanner.tsx, components/file-list/FileDetailsList.tsx, components/file-list/FileGridList.tsx, components/file-list/FileListChrome.tsx, components/file-list/FileListContextMenus.tsx, components/file-list/fileListInteractions.tsx, components/file-list/listSources.ts, components/sidebar/SidebarTreeSection.tsx, components/sidebar/SidebarWslSection.tsx, format.ts, pathAutocomplete.ts, store/actionsArchive.ts, store/actionsCore.ts, store/actionsDelete.ts, store/actionsHistory.ts, store/actionsShell.ts, store/actionsTransfer.ts, store/directoryWatch.ts, store/dragDrop.ts, store/folderSizes.ts, store/gitStatus.ts, store/launcher.ts, store/prefs.ts, store/shelf.ts, store/tabsDiskTree.ts, store/tabsFactory.ts, store/tabsHelpers.ts, store/tabsSession.ts, store/tags.ts


## 6. Porting risks
- Archive formats are the dominant cost (7z, rar, bzip2, LZMA/xz encoders).
- Job engine is straightforward: thread plus atomics plus poll; keep progress struct layouts identical.
- Watcher: overlapped ReadDirectoryChangesW lifecycle (cancel, join without blocking UI).
- Exact error strings and tags matter because the UI matches them.
