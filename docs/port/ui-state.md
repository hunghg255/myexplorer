# VeloFiles port: UI state (store) specification

Source of truth: `/home/user/velofiles-ref/src/store/*.ts` (+ `src/app/AppRuntime.ts`, `src/format.ts`, `src/archivePath.ts`).
The TS store uses NSH `signal`/`computed`/`resource` and NSH `Storage` (async string KV, JSON values). In the Zig port every slice becomes a plain struct owned by the app (or per-window) and read directly from the immediate-mode view; "signals" become fields + a `version: u32` counter where TS used `*Version()` signals (folder sizes, git, tags, archive passwords, drives, trash, WSL). Persistence: replace NSH `Storage` with files under the app config dir (suggest one JSON file per Storage key, same key names, so a future migration of VeloFiles settings is trivial) — see section 11.

Legend: **P** = persisted, **S** = session-only (memory), **W** = per-window, **G** = global (shared by all windows).

---------------------------------------------------------------------------------------------------

## 0. Cross-cutting conventions

* **Virtual paths** (string prefixes in a tab's pane `path`):
  * `home://` Home overview (`HOME_VIEW_PATH`)
  * `settings://` Settings page
  * `trash://` in-app Recycle Bin
  * `linux://` list of WSL distros (behaves like a folder listing of distro roots)
  * `disktree://<root>` DiskTree space analyzer for `<root>`
  * `tag://<color>` tag view (list of files with that tag; color in red/orange/yellow/green/blue/purple)
  * `archive://<archivePath>|<innerPath>` virtual folder inside an archive (separator `|`; inner path normalized to `/`, no leading/trailing `/`)
  * Predicates: `isVirtualView` = home|settings|trash|disktree; `isNonDirectoryPath` = virtual + tag + archive + linux; `isTransientPath` = settings|disktree|archive (not saved in session, replaced by `home://`); `isSplitEligiblePath` = not settings/trash/disktree.
* **Path keys**: case-insensitive Windows keys. `normalizePathKey` = trim, `/`->`\`, strip trailing `\`, lowercase. (Port must keep these semantics on Windows; on Linux/macOS the port target decision is open: keep case-insensitive compare only on Windows.) Drive root keys keep trailing `\` (`c:\`).
* **Browsable archive extensions**: .zip .7z .3mf .tar .tar.gz/.tgz .tar.bz2/.tbz2 .tar.xz/.txz .tar.zst/.tzst .rar. `.3mf` is both an archive and a 3D model.
* **Background jobs** (copy/move, delete, trash, compress, extract, folder size, git status, disk tree, quick-search) are polled every 40-50 ms from the UI; the port may keep polling or switch to a message queue, but the UI contract is "snapshot struct with state running|paused|done|cancelled|error".
* **Toast/notice**, **dialog**, **conflict prompt** etc. are per-window (`WindowActionUi`); transfers, clipboard, undo stack, shelf items, tags, prefs are global.

---------------------------------------------------------------------------------------------------

## 1. Preferences (`prefs.ts`) — G, P

Storage key `explorer.prefs.v1` (single JSON object; written on every setter, `persistPrefs()`), plus `explorer.folderLayouts.v1`. Hydrated once at startup (`prefsHydrated` promise; session restore, git env probe, updater wait on it). Unknown/invalid fields are ignored (type + range validated). Theme/accent/font/language are applied immediately after hydration.

### 1.1 Fields (name : type = default [validation]) — all in `explorer.prefs.v1`

| Field | Type | Default | Validation / notes |
|---|---|---|---|
| showHidden | bool | false | toggle `toggleShowHidden` (Ctrl-less; CommandBar View menu) |
| showFileExtensions | bool | true | hides extension of non-dir names when false (dotfiles keep full name) |
| compactView | bool | false | reduces details row height (see ui-screens FileListView) |
| iconStyle | "lucide"\|"system" | "system" | system = OS shell icons via `OsShell`; lucide = bundled icon set |
| sidebarOpen | bool | true | |
| sidebarWidth | f32 | 224 | accepted 180..360 on load; UI clamps 196..340 |
| detailsWidth | f32 | 268 | accepted 200..420 on load; UI clamps 220..380 |
| (detailsOpen) | bool | false | **NOT persisted** (S, global across windows) |
| theme | "system"\|"light"\|"dark"\|"dark-gray" | "system" | `setThemePreference` -> rebuild theme; dark-gray maps to scheme "dark" with DARK_GRAY_SURFACE overrides |
| accentColor | blue\|purple\|green\|orange\|rose\|slate | blue | |
| language | "system"\|"en"\|"zh-CN" | "system" | `applyLanguagePreference`; system = OS locale |
| fontFamily | "bundled"\|"system"\|<family name> | "bundled" | trimmed; empty -> bundled |
| fontSize | int | 14 | clamp 12..18; presets 12,13,14,15,16,18 |
| windowBackdrop | "none"\|"window"\|"sidebar" | "window" | translucent window material; when != none the root/background colors use alpha (bg 65%, card 90%) |
| quickGrid | FavoriteFolder[] | first 6 of `FileSystem.quickAccess()` excluding id "home" | sidebar top icon grid. Entries need non-empty path+label |
| favorites | FavoriteFolder[] | [] | sidebar Favorites list (pinned custom folders) |
| quickSearchEnabled | bool | true | master switch for launcher/global search/index |
| globalHotkeyEnabled | bool | false | |
| globalHotkeyCombo | "alt+space"\|"ctrl+shift+space"\|"ctrl+alt+space"\|"alt+q" | "alt+space" | |
| floatingLauncher | bool | true | launcher as separate floating popup window vs in-window modal |
| minimizeToTray | bool | false | close button hides to tray; also sets quit mode "explicit" |
| singleWindowMode | bool | false | second-instance launches open tab instead of new window |
| defaultOpenLocation | home\|desktop\|downloads\|documents\|user | "home" | start dir for new tabs / non-primary windows. home -> `home://`, user -> home dir, else quickAccess id path |
| restoreTabsOnStartup | bool | true | when false the session key is removed on every write |
| autoDownloadUpdates | bool | true | |
| fileTagsEnabled | bool | true | gates tag UI and launcher `tag:` queries |
| autoCalculateFolderSizes | bool | false | auto-run folder size calc for visible folders |
| diskTreeEnabled | bool | false | gates DiskTree entry points |
| diskTreeMetric | "size"\|"files" | "size" | legacy value "age" migrates to metric size + sort oldest |
| diskTreeSort | "metric"\|"oldest"\|"newest" | "metric" | |
| diskTreeShowHidden | bool | true | |
| diskTreeApparentSize | bool | false | apparent vs on-disk size |
| diskTreeDepth | int | 2 | clamp 1..3 |
| diskTreeWorkerPreset | "miser"\|"balanced"\|"aggressive"\|"max" | "balanced" | `resolveDiskTreeWorkers(preset,cpus)`: miser = cpus>=4 ? max(2,min(4,cpus/8)) : 1; balanced = max(2,min(cpus,cpus/4)); aggressive = max(2,min(cpus,cpus/2)); max = cpus |
| gitStatusEnabled | bool | true | |
| gitLiveWatchEnabled | bool | true | |
| gitExecutablePath | string | "" | empty = auto-detect |
| gitShowCleanBadge | bool | true | |
| gitShowIgnoredBadge | bool | false | |
| gitShowStatusBarBranch | bool | true | |
| gitScanChildRepos | bool | true | |
| gitLocalDrivesOnly | bool | true | |
| gitTimeoutSecs | int | 5 | clamp 1..60 |
| gitMaxChildRepos | int | 64 | clamp 8..256 |
| gitMaxConcurrency | int | 2 | clamp 1..4 |
| pinnedShellVerbs | PinnedShellVerb[] | [] | pinned Windows shell context-menu verbs, order = display order |
| detailsColumns | {name,modified,kind,size} widths | name 280, modified 128, kind 112, size 96 | clamp per col: name 140..800, modified 88..280, kind 64..260, size 64..220 |

Types: `FavoriteFolder{id?:string, path, label}`; `PinnedShellVerb{key,label,iconUri?,shortcut?,hasSubmenu?,absentContexts?:("file"|"dir"|"background")[]}`.

### 1.2 Per-folder layout memory — `explorer.folderLayouts.v1`

`Record<folderLayoutKey, {viewMode?, gridSize?, sortKey?, sortDir?, groupBy?}>`, LRU-ish cap 500 entries (oldest keys dropped on insert). Only paths with non-empty `folderLayoutKey` participate: virtual views `home://`, `settings://`, `trash://`, `disktree://*` give "" (no memory); `tag://` and `archive://` keys are lowercased; drive roots `c:` -> `c:\`; otherwise trimmed + lowercased path. Entries equal to the defaults are removed (`groupBy` equal to the folder default is deleted).

Defaults: viewMode `details`, gridSize `md`, sortKey `name`, sortDir `asc`, groupBy `none`. **Downloads folder special case** (path of QuickAccess id `downloads`, else `<home>\Downloads`): sortKey `modified`, sortDir `desc`, groupBy `modified`.

Setters: `setFolderViewMode`, `setFolderGridSize` (also forces viewMode=grid), `setFolderSort(path,key)` (clicking same key toggles dir; new key starts desc for modified/size, asc for name/kind), `setFolderSortDirection`, `setFolderGroupBy`. A global-search pane forces `details` view.

Types: ViewMode `details|grid|columns`; GridIconSize `xl|lg|md|sm`; SortKey `name|modified|kind|size`; SortDir `asc|desc`; GroupByKey `none|name|modified|kind|size`.

### 1.3 Non-persisted prefs/runtime fields (S)

`detailsOpen`; `systemFonts[]`, `systemFontsLoading`, `systemFontsLoaded` (`loadSystemFonts(force)` via `OsShell.systemFonts()`); `quickAccessSyncStatus`, `quickAccessSyncing`; `launchAtLogin: bool|null` (null = unknown) + `launchAtLoginBusy` (reads/writes OS login-item via `Application.launchAtLogin()/setLaunchAtLogin()`; refreshed at start and on settings open).

### 1.4 Actions

`toggleShowHidden`, `setShowFileExtensions`/`toggleShowFileExtensions`, `setCompactView`/`toggleCompactView`, `setIconStyle`, `setThemePreference`, `setAccentColor`, `setLanguagePreference`, `setFontFamilyPreference`, `setFontSizePreference`, `resetTypographyPreferences` (-> bundled, 14), `loadSystemFonts`, `setWindowBackdrop`, `toggleSidebar`, `toggleDetailsPane`, `setSidebarWidth`, `setDetailsWidth`, `setQuickSearchEnabled`, `setGlobalHotkeyEnabled`, `setGlobalHotkeyCombo`, `setFloatingLauncher`, `setMinimizeToTray`, `setSingleWindowMode`, `setDefaultOpenLocation`, `setRestoreTabsOnStartup`, `setAutoDownloadUpdates`, `setFileTagsEnabled`, `setAutoCalculateFolderSizes`/`toggleAutoCalculateFolderSizes`, `setDiskTree*` (Enabled, Metric, Sort, ShowHidden, ApparentSize, Depth(clamp 1..3), WorkerPreset), `setGit*` (StatusEnabled, LiveWatchEnabled, ExecutablePathPref, ShowCleanBadge, ShowIgnoredBadge, ShowStatusBarBranch, ScanChildRepos, LocalDrivesOnly, TimeoutSecs, MaxChildRepos, MaxConcurrency), `refreshLaunchAtLogin`, `setLaunchAtLogin`, `syncWindowsQuickAccessNow` (imports Windows Quick Access pinned folders via `OsShell.windowsQuickAccess()` into `favorites`, skipping duplicates of standard quick access/quickGrid/favorites; status text via i18n `settings.quickAccess.*`), `moveSidebarShortcut(srcZone,srcPath,dstZone,dstIndex)` (zones `grid`|`favorites`; reorder within or move between lists, de-dupes at destination), `isFavorite`, `toggleFavorite(path,label?)` (label defaults to folder title), `removeFavorite`, `isShellVerbPinned`, `togglePinnedShellVerb(key,label,meta)`, `syncPinnedShellVerbMetadata(liveItems,context)` (refresh cached icon/shortcut/submenu; mark `absentContexts` when a live menu for that context lacks the verb), `movePinnedShellVerb(key,up|down,visibleKeys?)`, `reorderPinnedShellVerb(key,toIndex,persist)`, `clearPinnedShellVerbs`, `setDetailsColumnWidth(col,w,persist)`, `resetDetailsColumnWidth(col)`.

Appearance application: `applyCurrentAppearance()` = set theme (preset+accent+font stack) + color scheme (dark-gray -> dark) + ui font size. See ui-design.md.

---------------------------------------------------------------------------------------------------

## 2. Tabs / panes / navigation (`tabs*.ts`) — W (one `TabsStore` per window)

### 2.1 Data model

```
PaneState { path, history[], historyIndex, selectedPaths[], selectionAnchor?, selectionFocus?, searchQuery, searchScope: folder|global }
ExplorerTab { id "tab-N" (monotonic), pinned, dualPane, activePane: left|right, left: PaneState, right: PaneState }
SavedTabSnapshot { pinned, dualPane, activePane, leftPath, rightPath }
ClosedTabEntry = SavedTabSnapshot + index
DiskTreeTabSession { scanId, rootPath, includeHidden, apparentSize, focusedPath, listTab: items|largest, filterQuery, selectedCategory|null }
```

TabsStore (per window) state:
`tabs[]`, `activeTabId`, `closedTabs[]` (stack, max 20 = `MAX_CLOSED_TABS`), `recentPaths[]` (max 8, MRU, only real dirs), `editingPath: bool` (address bar in text-edit mode), `keyboardZone: files|sidebar-grid|sidebar-favorites|sidebar-tree`, `selectionScrollSeq` / `focusPaneSeq` (counters to request scroll-into-view / focus on files pane), `leftGridColumnCount`/`rightGridColumnCount` (UI-measured, clamp 2..14, default 6), per-pane directory listing resources (`listing`, state pending|refreshing|ready|error, error string), per-pane global-search resource (+ retry tick 450 ms), `refreshTick` per pane, `diskTreeSessions: Map<tabId, DiskTreeTabSession>`, isPrimary flag (only primary window writes the session file).

Derived: `activeTab`, `dualPaneEnabled`, `activePane` (left when not dual), `currentPath`, `searchQuery`, `searchScope` (forced `folder` when quickSearch disabled), `paneIsGlobalSearch` (scope global && non-empty query), `canGoBack/Forward/Up`, `pathSegments` (breadcrumb; archive host segments + archive crumbs; WSL: [WSL(linux://), distro, tail...]), `visibleEntries` per pane, `selectedEntries`, `primarySelectedEntry` (selectionFocus else first), per-pane view/sort/group derived from per-folder prefs.

Listing load (`loadPaneListing`): `linux://` -> WSL distros as folder entries; `archive://` -> `FileSystem.listArchiveDir(archivePath, inner, cachedPassword)`; `tag://c` -> `FileSystem.statEntries(taggedPaths(c))`; else `FileSystem.listDir(path, showHidden)`. Reloaded when: path, showHidden, refreshTick, tagsVersion (tag view), archive password version, WSL version change. Virtual views (home/settings/trash/disktree) have no listing.

Entry ordering (`orderPaneEntries`): filter `name` contains searchQuery (case-insens.) -> sort (`sortEntries`) -> if groupBy != none flatten groups (`groupEntries`). Sorting rules: folders first in asc, last in desc; name uses native Windows logical+pinyin rank (`OsShell.nameSortRanks`), modified by `modifiedMs`, size by bytes (folders use cached recursive size else -1), kind by `kindLabel` localeCompare; ties by name rank. Group buckets: name (0-9, A-H, I-P, Q-Z, Other), modified (Today, Yesterday, Earlier this week [Mon-based], Last week, Earlier this month, Last month, Earlier this year, A long time ago, Unspecified), size (Unspecified, Empty, Tiny 0-16KB, Small 16KB-1MB, Medium 1-128MB, Large 128MB-1GB, Huge >1GB; folders use cached folder size), kind (kindLabel; Folder first). Group order is reversed for the opposite sort direction as in `groupEntries(groupDir)`.

Global search (scope global): `QuickSearch.searchAsync(q,"files",dirHint,200)` (starts index if idle/standby, retries after 450 ms while indexing), results stat'ed via `FileSystem.statEntries`; result entries replace listing; forced Details view.

### 2.2 Actions (TabsStore API; all `schedulePersistTabSession()` where marked *)

Navigation: `navigate(path, pane?, {keepZone})*` (trim; push history truncating forward; clears selection+search; adds to recentPaths if real dir; same-path = just clear search; focuses file pane unless virtual target), `navigateAndSelect(parentDir, targetPath)*` (also bumps selectionScrollSeq), `selectItemsInFolder(folder, paths)` (find tab showing folder, activate, select), `goBack/goForward/goUp(pane?)*` (goUp: archive -> parent archive dir or host folder; WSL distro root -> `linux://`; else `parentDir`), `refresh()` (refresh drives, bump tick, bump trash version), `bumpRefreshTick(pane?)` (also invalidates folder-size + git caches for that dir), `bumpRefreshTickAllWindows()`.

Tabs: `openNewTab(path?, selectPath?)*` (default path = `resolveDefaultOpenPath()`), `closeTab(id)*` (never closes the last tab; pushes snapshot to closed stack unless a single-pane settings tab; activates neighbour `min(idx, len-1)`), `closeOtherTabs/closeTabsToLeft/closeTabsToRight/closeAllTabs*` (pinned tabs are skipped; if all closed a new default tab is made; preferred active = invoking tab), `reopenClosedTab*` (pop stack, reinsert at stored index; disktree path degrades to its root dir if DiskTree disabled), `selectTab(id)*`, `togglePinTab(id)*`, `reorderTab(id, insertSlot)*`, `duplicateTab(id)*` (appends after end, fresh history), `openSettings()` (reuse existing settings tab else new), `closeSettings()` (close tab if >1, else back, else home), `openTrash()` (navigate `trash://`), `openDiskTree(path?)` / `closeDiskTree()` (needs `diskTreeEnabled`; reuses existing tab for same root), `closeOwnDiskTreeTabs`, `detachTab(id,{allowLast,preservePinned})` / `adoptTab(tab, index?)` (for cross-window moves), `moveTabToNewWindow(id, pos?, srcWin?)`, `moveTabToWindow(id, srcWin, dstWin, index?)` (closes source window if it was the sole tab).

Dual pane: `toggleDualPane()*` (right pane = copy of left path; animated unless reduced motion), `setActivePane`, `switchActivePane` (Tab key), `swapDualPanes*`, `syncPaneToOther(src)` (navigate other pane to src path), `mergeTabIntoDualPane(srcTabId, dstTabId, side)*` (needs `canTabMergeIntoDualPane(src)` = single-pane & split-eligible and `canTabAcceptSplit(dst)`), `splitPaneToNewTab(pane, tabId?)*`.

Selection: `selectOnly(path,pane?)`, `setSelection(paths,pane?,{anchor,focus})` (dedupe, no-op if identical), `toggleSelect(path)` (Ctrl-click), `selectRange(target,pane,additive)` (anchor..target in visible order; additive merges), `moveSelection(delta, extend, pane?)` (uses focus; bumps scroll seq), `selectEdge(first|last, extend)`, `selectAll()`, `clearSelection(pane?)`, `removePathsFromSelection(paths)` (all tabs, case-insens.), `setEditingPath(bool)`, `setKeyboardZone(zone)`, `requestPaneFocus()`.

View: `setViewMode/GridSize/Sort/SortDirection/GroupBy(value, pane?)` write per-folder layout prefs of that pane's path. Search: `setSearchQuery(q)` (active pane), `setSearchScope(folder|global,pane?)` (global only if quickSearch enabled), `toggleSearchScope`, `clearSearch`.

DiskTree sessions: `getDiskTreeSession/setDiskTreeSession (releases previous scan if scanId changed)/updateDiskTreeSession(patch)/releaseDiskTreeSession`; sessions are pruned when the tab no longer shows that disktree root; `clearAllDiskTreeSessions` + `DiskTree.cancelAll()`.

### 2.3 Session restore (`tabsSession.ts`) — key `explorer.session.v1`, P, primary window only

Payload `{activeIndex, tabs:[SavedTabSnapshot]}`; transient paths (settings, disktree, archive) are skipped (tabs whose active pane is transient are dropped; non-active transient side becomes `home://`). Written debounced 150 ms after any tab mutation (`schedulePersistTabSession`), flushed on app quit (`flushTabSession` writes only if the user mutated tabs or restore is off). If `restoreTabsOnStartup` is false the key is removed instead. Hydration at startup (only when the primary window has no explicit initial path/tab/`skipSessionRestore`, and before the user touched tabs): wait prefs, read key, stat all real paths (`FileSystem.statEntries`), keep only paths that are existing directories (virtual non-directory paths kept as-is) else `home://`; max 24 tabs; clamp activeIndex; history is reset (fresh `makePane`). Cold-start CLI target (`/select,path`, `--select`, bare path, `file://` URLs) marks the primary window `skipSessionRestore`.

Initial path of a window: `options.initialTab.left.path ?? options.initialPath ?? (isPrimary ? FileSystem.currentDir() : resolveDefaultOpenPath())`.

### 2.4 Global shared signals (in `tabsHelpers.ts`) — G, S

`quickAccessItems` (from `FileSystem.quickAccess()`), `drives: DriveInfo[]` (async refresh `OsShell.drivesAsync()`, de-duped compare of path/label/total/free; min-interval throttle param; initial kick-off at startup; sync fallback `OsShell.drives()`), `cloudDrives: CloudDriveItem[]` (`OsShell.cloudDrivesAsync()`), `wslDistros: WslDistroItem[]` (+`wslVersion` counter), `trashVersion` counter. Refresh triggers: app regains focus (min 2000 ms), `refresh()`, after delete/trash, sidebar mount.

---------------------------------------------------------------------------------------------------

## 3. Per-window action UI (`actionsCore.ts` `WindowActionUi`) — W, S

Fields: `dialog: ExplorerDialog|null` (kinds: newFolder, newFile, batchRename{entries}, compress{paths,defaultName,pane}, extract{entry,defaultDestDir,pane}, archivePassword{archivePath,archiveName,invalidAttempt}), `inlineRename{pane,entry}|null`, `inlineRenameDraft: string`, `quickLookEntry`, `propertiesEntry`, `conflictPrompt` (+resolver), `archivePasswordResolver`, `notice`, `toasts[]` (+timers).

Toasts: max 3 visible (evict oldest non-error first); tone success|info|warning|error; default durations error 10 s, warning 5 s, others 3.5 s; identical (message,tone) toast is deduped by moving to front and refreshing timer; hover pauses (`pauseToastTimer`) and on leave `resumeToastTimer` grace 4 s (error) / 2 s; errors are logged and localized via `localizeNativeError`. `dismissToast(id)`, `dismissNotice()` (dismiss newest).

Global (G,S) in actionsCore: `clipboard {mode copy|cut, paths}` (internal; archive paths excluded), `systemClipboardFiles[]` (read via `Clipboard.readFiles()` on app activate and before paste; an internal clipboard is cleared if the OS clipboard changed since the internal copy), `activeTaskCount` (background-task counter; drives taskbar progress and quit confirmation), `activeTransfers: ActiveTransferProgress[]` (`taskKey, windowId, jobId, kind copy|move|compress|extract|delete|trash, destDir, targetLabel?, totalBytes, transferredBytes, totalItems, processedItems, currentName, bytesPerSec, paused?, cancelling`). Taskbar progress is aggregated over jobs (bytes if any total bytes else items; states normal/paused/indeterminate; failure -> error state for 2.5 s). `togglePauseActiveTransfer(taskKey?)` (copy/move only), `cancelActiveTransfer(taskKey?)` (routes to transfer/archive/delete/trash cancel), `confirmQuitIfBusy()` (alert "keep running" / "quit anyway").

Quick Look: `openQuickLook(entry?)` (disabled for browsable archive files), `closeQuickLook`, `toggleQuickLook`, `stepQuickLook(+/-1)` (wraps around visible list, skips archive files, selects stepped entry). Properties: `openProperties(entry?)`, `openFolderProperties(path)` (synthetic entry fallback), `closeProperties`. Dialog openers: `openNewFolderDialog`/`openNewFileDialog` (no-op in non-directory views), `askArchivePassword(archivePath,name,invalid)` (promise), `resolveArchivePasswordPrompt`, `closeDialog` (cancels pending archive password), `askConflictResolution` / `resolveConflictPrompt(choice,applyAll)` / `cancelConflictPrompt`.

ConflictChoice `overwrite|skip|keepBoth|cancel`; TransferConflictPrompt `{kind copy|move|extract, destDir, source, existing, sourceFolderLabel?, destFolderLabel?, conflictIndex, totalConflicts}`.

---------------------------------------------------------------------------------------------------

## 4. History / undo-redo (`actionsHistory.ts`) — G, S (not persisted)

`undoStack`, `redoStack` of `UndoRecord{kind copy|move|rename, pairs[{from,to}], label}`, cap 50. `pushUndo` clears redo. Labels i18n: `actions.histRenameOne|histBatchRename|histCopyOne|histCopyMany|histMoveOne|histMoveMany`. `canUndo/canRedo/undoLabel/redoLabel`. `undoLastAction`/`redoLastAction` replay async (guarded by `isReplayingHistory`): copy undo = delete destination (`FileSystem.deleteEntriesAsync`), redo = re-copy; move/rename undo = `moveExactAsync(to -> from)`; rename uses synchronous two-phase rename. Partial failure keeps remaining pairs on the source stack and reports `actions.undoFailed/redoFailed {action,done,total,error}`. After success: invalidate folder sizes for touched parents, `migrateMovedTags`, remove moved paths from selections, reselect renamed paths, bump all windows' refresh.

Other actions here: `createFolder(name)`/`createFile(name)` (return error string or null; select created; no undo record), `renameEntry(entry,newName,pane)` (records undo, migrates tags), `batchRenameEntries([{entry,newName}])` (two-phase rename with temp names `.velofiles_batch_tmp_<stamp>_<i>_<seq>` and full rollback on failure; one undo record), `startInlineRename(entry?,pane?)` (not in archive/virtual views; sets draft = current name), `cancelInlineRename` (also auto-triggered when active tab or path changes), `commitInlineRename(raw?)`, `openRenameDialog` (>=2 selected -> batch rename dialog; else inline), `openBatchRenameDialog`.

---------------------------------------------------------------------------------------------------

## 5. Transfers, delete, shell, archive actions

### 5.1 Transfers (`actionsTransfer.ts`)
`transferEntries(kind copy|move, paths, destDir)`: (1) refuses if a conflict prompt is open; (2) stats source+expected destination paths; (3) for each source whose destination exists and is not the same folder ask conflict prompt (overwrite / skip / keepBoth / cancel, "apply to all"); same-dir move is skipped, same-dir copy -> keepBoth; (4) `FileSystem.startTransferJob(plan,dest,kind)` and poll every 40 ms updating `activeTransfers`; (5) on completion: invalidate folder sizes (dest and, for move, source parents), migrate tags for moves, remove moved paths from selection, push undo for non-overwritten pairs, bump refresh all windows; (6) toasts `copiedTo*/movedTo*` (+ replaced/skipped detail suffix), partial error, cancelled variants. `pasteHere(pane?)` (uses internal clipboard, else system clipboard files as copy; for cut leaves unprocessed paths on clipboard), `copyToOtherPane/moveToOtherPane(srcPane,paths)` (dual pane), `dropEntriesToFolder(kind,paths,dest)` (all-archive-paths -> extract; filters archive paths and ancestor drops), `importDroppedFiles(uris,dest)` (external OS drop; ignores self-drop of an outbound drag).

### 5.2 Delete / trash (`actionsDelete.ts`)
`confirmDelete(entries?, permanent)`: ignores archive-view entries. Trash path: no confirmation, `OsShell.startTrashJob` polled; error `RECYCLE_TOO_LARGE:<limit>` / `RECYCLE_UNAVAILABLE:` -> alert offering permanent delete (`promptPermanentDeleteFallback`). Permanent (Shift+Delete): AlertDialog confirm (title with name/count, `actions.deletePermDesc`, buttons Cancel / "Delete permanently" destructive) then `FileSystem.startDeleteJob`. Before both: `Git.unwatchUnder(paths)`. After: invalidate folder sizes of parents, remove from selections, refresh drives, bump all windows + trash version; toasts trashed/deleted/cancelled.

### 5.3 Shell actions (`actionsShell.ts`)
`openInTerminal(path?)`, `openInVsCode(path?)`, `openFileLocation(shortcut)` (resolve .lnk target, navigate+select), `runAsAdministrator`, `setAsDesktopWallpaper`, `revealInFileExplorer` (OS explorer), `copyPathsToClipboard(paths?)` (newline-joined text; defaults to selection, else current dir), `openEntry(entry,pane?)` (dir -> navigate; archive inner file -> extract+open; browsable archive -> navigate `archive://`; else `OsShell.openExternal`), `pinFolderPaths`/`pinDroppedFolders` (-> favorites; only dirs; toasts), `openFolderPathsInTabs`/`openDroppedFoldersInTabs`, `tagPathsWithColor`/`tagDroppedUrisWithColor`, `revealPathInExplorer(path)` (open new tab at folder / parent+select; used by DiskTree), `calculateCurrentFolderSizes(pane?,force)` (all visible folders; channel `<windowId>:<pane>`), `cleanupDiskTreeScans`.

### 5.4 Archive actions (`actionsArchive.ts`) 
`openCompressDialog(paths?,pane?)`, `compressEntries(paths,destDir,format,archiveName?,password?)` (format `ArchiveFormat`; `FileSystem.startCompressJob`, polled 40 ms, shown in transfer banner), `compressToZip`, `openExtractDialog(entry,pane?)`, `openExtractCurrentArchiveDialog`, `extractArchiveEntry(entry, destDir, ...)` (pre-inspects conflicts `FileSystem.inspectExtractConflicts`, shows conflict dialog with kind "extract", password prompt loop on `ARCHIVE_PASSWORD_REQUIRED/INVALID_PASSWORD`), `extractSelectedArchiveItems(paths,dest)`, `extractCurrentArchiveAll`, `openArchiveInnerEntry(archive,inner)` (extract to temp + open), `openArchiveInExplorer(path,newTab?,pane?)`, `unlockArchiveAndRefresh`. Session password cache: `archivePasswords.ts` (Map normalized-path -> password, G,S, version counter; `get/set/clear/clearAll`; errors classified by prefix).

---------------------------------------------------------------------------------------------------

## 6. Tags (`tags.ts`) — G, P

Key `explorer.tags.v1`: `Record<normalizedPathKey, {path, tags:TagColor[]}>`. 6 colors: red #ef4444, orange #f97316, yellow #eab308, green #22c55e, blue #3b82f6, purple #a855f7 (ids stable; labels localized `tags.*`). `tagsVersion` counter. API: `tagsForPath`, `hasTag`, `addTagToPaths(paths,color)->count`, `toggleTagOnPaths` (remove if all have it), `clearTagsOnPaths`, `migrateMovedTags(pairs)` (relocates direct and descendant tag records after move/rename incl. ancestor moves), `taggedPathsForColor`, `allTaggedRecords`, `tagCounts` (computed per color), `tagViewPath(color)`, `isTagView`, `tagColorFromPath`. Gated at UI level by `fileTagsEnabled`.

## 7. Shelf (`shelf.ts`) — G items (S), W open flag

`shelfItems: {entry:FileEntry, parentPath}[]` (global, **not persisted**), `shelfOpenByWindow: Record<windowId,bool>`. Derived `shelfCount`, `shelfTotalBytes` (files only). `SHELF_DROP_SENTINEL = "__shelf__"` for drop target. Only real local paths are stageable (not virtual, not archive). Actions: `openShelf/closeShelf/toggleShelf(win?)` (animated 200 ms unless reduced motion), `addEntriesToShelf(entries)` (dedupe by normalized path; opens shelf; toast `shelf.addedOne/addedMany/alreadyInShelf`), `addSelectedToShelf`, `addPathsToShelf(paths)` (stat first), `removeFromShelf(path)`, `clearShelf`, `transferShelfToCurrentDir(copy|move)` (toast `shelf.openFolderToTransfer` if current view not a directory; move removes moved items and closes shelf if empty), `isInShelf`, `cleanupWindowShelf(win)`.

## 8. Folder sizes (`folderSizes.ts`) — G, S

LRU cache (2000 entries) key = path lowercased w/o trailing slash -> `{bytes,fileCount,modifiedMs}` (valid only while `modifiedMs` matches the entry). `folderSizesVersion` counter, `calculatingPaths` map (ref-counted). `calculateFolderSizes(entries, {force, channel})` starts `FileSystem.startFolderSizeJob(paths)` per channel (stop previous job on same channel), polls every 50 ms (`pollFolderSizeJob` -> `newlyCompleted[{path,bytes,fileCount}]`, `done`). Never recalculates already-cached or already-in-flight keys unless forced. `folderSizeFor(path,modifiedMs?)`, `isFolderSizeCalculating`, `cancelFolderSizeChannel`, `invalidateFolderSizesForDir(dir)` (dir + descendants), `clearFolderSizeCache`, `cleanupFolderSizeJobs`. Consumers: Details Size column, sort/group by size, DetailsPane, StatusBar, auto-calc pref.

## 9. Directory watch (`directoryWatch.ts`) — G, S

`syncDirWatchers(paused)`: collect real-dir paths of left (and right if dual) pane of every window's active tab, de-dupe by key, send to `FileSystem.setWatchedDirs(paths)` only when the key signature changes; poll `FileSystem.takeDirChanges()` every 250 ms and bump the matching pane's refresh tick in each window. Paused (all watchers stopped) when app lifecycle is `background`. `stopDirWatchers`.

## 10. Git (`gitStatus.ts`, `gitWatch.ts`) — G, S

State: `gitEnvironment {available, version, executablePath, error}` (probed async at startup; re-probed if a custom path pref exists after hydration; `refreshGitEnvironment`, `applyGitExecutablePath(path)`), caches `entryStatusCache` (LRU 4000, key = normalized path -> `GitEntryStatus{path,status,isRepoRoot,branch?,ahead,behind}`), `dirSummaryCache` (LRU 256, dir -> `GitRepoSummary{repoRoot,branch,detached,ahead,behind,modifiedCount,stagedCount,untrackedCount,conflictCount,isClean}|null`), `dirChildReposCache`, `gitStatusVersion` and `gitRefreshSeq` counters. Status kinds: none, clean, ignored, untracked, added, deleted, modified, conflict (folder bubbling priority conflict 5 > modified 4 > deleted 3 > added 2 > untracked 1). `gitVisibleBadgeFor(path)` applies prefs (clean / ignored badge toggles). `requestGitStatusForDir(dir, entries, {channel,force})` -> `Git.startDirQuery(dir, childPaths, childIsDirs, showIgnored, scanChildRepos, localDrivesOnly, timeoutSecs, maxChildRepos, maxConcurrency, force)` polled every 45 ms (`pollJob` -> `repoSummary`, `updates[]`, `done`). `invalidateGitStatusForDir`, `clearGitStatusCache`, `triggerGitStatusRefresh(dir?)` (status bar click), `bumpGitRefreshSeq` (called on window focus), `handleWatchedReposDirty`, `cleanupGitStatusJobs`.
Watch (`gitWatch.ts`): `syncGitWatchers(paused)` -> `Git.setWatchedRepos(roots)` (roots from active panes' repo summaries, else up to 12 discovered child repos per pane, max 16 total; signature-diffed) + poll `Git.takeDirtyRepos()` every 250 ms -> `handleWatchedReposDirty`. Disabled when `gitStatusEnabled`/`gitLiveWatchEnabled` false or app in background.

## 11. Launcher (`launcher.ts`) — G, S (MRU P)

Persist: `explorer.quicksearch.mru.v1` = `[{path,count}]` top 120 by count (also pushed to `QuickSearch.hydrateMru`).
State: `launcherOpen`, `launcherQuery`, `launcherScope all|apps|files` (cycle order all->apps->files), `launcherSelectedIndex` (wraps), `launcherNotice` (3 s auto-clear), `globalHotkeyError` (`{in-use,combo}`|`{raw,message}`), `indexStatus` (`IndexStatus`: state idle|standby|indexing|ready, indexedFiles, indexedApps, serviceInstalled, serviceConnected, serviceUpdateAvailable, ...), `serviceUpdateDismissed`, `serviceUpdating`, `indexVersion`, `launcherFocusSeq`, async file search state `{query,scope,items,elapsedMs,totalIndexed}` + `fileSearchPending`.
Result pipeline (`launcherResults`, top 50 by score): (1) `tag:` mode (when fileTagsEnabled): `tag:` lists all tagged records, `tag:<color> [filter]` adds an "Open tag view" item (score 2000) and filters; (2) instant tier: calculator result when query starts `=` (score 100000, Enter copies value), installed apps from `QuickSearch.search(raw,"apps","",48)` (unless scope=files); (3) async full-disk file/folder hits `QuickSearch.searchAsync(raw,scope,currentDir,48)` debounced 15 ms (0 ms on scope change), skipped for `=`, `tag:`, scope apps, and a single ASCII char in scope all; while a newer query is pending the previous hits are narrowed client-side; (4) in scope all also Favorites/quick-grid folders (empty query: score 180 listing; else simple text score +160). Item kinds calc|app|folder|file|favorite; `run(reveal?)`: app -> `QuickSearch.launchApp` (reveal -> navigateAndSelect the exe), folder -> navigate, file -> `OsShell.openExternal` (reveal -> navigateAndSelect). Each run records usage (`QuickSearch.recordUsage`, MRU count).
Lifecycle `syncQuickSearchLifecycle()` (effect on prefs): disabled -> stop poller, unregister hotkey, close launcher, `QuickSearch.stopIndex()`; enabled -> `startIndex([])` if idle + poll status every 300 ms while indexing; if `globalHotkeyEnabled` register combo via `GlobalShortcut.register` (error states above). Global hotkey press: floating-launcher mode toggles launcher; otherwise focuses explorer window then opens. `setQuickSearchIdle(true)` when app backgrounded (tray) for index service light sleep. Actions: `openLauncher(scope?)`, `closeLauncher`, `toggleLauncher`, `setLauncherQuery`, `setLauncherScope`, `cycleLauncherScope`, `setLauncherSelectedIndex`, `moveLauncherSelection(delta)`, `activateLauncherItem(reveal)`, `rebuildSearchIndex`, `relaunchAsAdminForNtfs`, `installIndexService`/`uninstallIndexService` (poll 400 ms up to 40/25 ticks), `dismissServiceUpdateBanner`, `notifyLauncherWindowFocused`.

## 12. Updater (`updater.ts`, `releaseNotes.ts`) — G, S (+2 P keys)

Persist: `explorer.updater.lastSeenVersion.v1` (string), `explorer.updater.pendingReleaseNotes.v1` (ReleaseNotesEntry JSON, consumed once).
State: `updateStatus` idle|checking|available|downloading|ready|up-to-date|dev|error, `availableUpdate {version, notes, url, canInstall,...}`, `updateProgress {received,total|null}`, `updateError`, `installQueuedOnQuit`, `updateCancelling`, `releaseNotesModal {windowId, entry}` (entry `{version,date?,notes,url,source: post-update|current|available}`).
Behaviour: only in a packaged build (`isUpdaterPackaged`); startup check 4 s after prefs hydrate, retries at +30 s and +120 s on failure, then every 6 h; silent checks never show errors; auto-download + `installOnQuit` staging when `autoDownloadUpdates && canInstall`; manual check from Settings About -> statuses (`dev` when not packaged); `downloadAvailableUpdate({autoQueueOnQuit,quiet})` with AbortController cancel (`cancelUpdateDownload`, also on quit); `applyUpdateNow()` (confirm if busy, persist pending release notes, `installAndRestart`), `applyUpdateOnQuit()`, `openUpdateDownloadPage()`; localized notes re-fetched on language change while status is available (`refreshAvailableUpdateLocale`); post-update What's New modal shown once when `lastSeenVersion` differs (first install records version silently); `openCurrentReleaseNotes`, `openAvailableReleaseNotes`; `githubReleaseUrlForVersion(v)` = `https://github.com/shixiaozhong/VeloFiles/releases/tag/v<v>`; tray label/tooltip mapping `describeTrayUpdateState(status, version, pct)` (ready -> install action + badge icon; available -> open About + badge; downloading -> pct text; else "Check for updates"). Bundled notes in `src/releaseNotes.ts` keyed by version+locale.
Port note: the Zig port needs its own updater backend (GitHub Releases `latest.json`) or this slice is deferred; UI states/banner/menu must still exist (see ui-screens).

## 13. Windows / multi-window (`windows.ts`) — G, S

`openWindows: ExplorerWindowSpec[]` (initial `[{id:"main", isPrimary:true}]`), `focusedWindowId`, `currentWindowId()` (context else focused). Spec `{id, initialPath?, selectPath?, initialTab?, isPrimary?, skipSessionRestore?, defaultPosition?}`. `openExplorerWindow(opts)` (id `win-N`, cascades +28,+28 from the focused window's bounds, else center; or `position` from tab detach), `removeExplorerWindow(id)`, `focusExplorerWindow(id?)` (re-creates if missing), `setFocusedWindowId`, `hasVisibleExplorerWindow`, `markPrimaryWindowSkipSessionRestore`. Window properties: title "VeloFiles", hidden native title bar (height 40 custom), default 1220x780, min 820x520, restore bounds only for primary, backdrop from pref. Close behaviour: non-sole window -> remove; sole window: minimizeToTray -> hide; no tasks -> cancel update download + close; else `requestAppQuit` confirm (`confirmQuitIfBusy`). `closeOnPress` disabled for sole window while tasks/downloads are active or tray mode on. Focus event: set focused id + `bumpGitRefreshSeq`.
CLI/relaunch: `parseLaunchTarget(args,cwd)` handles `/select,"p"`, `/select=p`, `/select:p`, `--select=p`, `-select,p`, `/select p`, bare path, quoted, `file://` (UNC aware), relative to cwd; `createRelaunchCoordinator` merges `reopen` and `secondInstance` events (50 ms defer; 250 ms window; chooses: no target -> show window / new tab (single-window mode) / new window; target -> active window if single-window mode or hidden, else new window). Launch target semantics in `AppRuntime.applyLaunchTargetInActiveWindow` (dir -> open tab/navigate; file or /select -> parent + select; cold-start reuses current tab; also `OsShell.captureShellSelection` to reselect multiple items passed by the OS shell).

Launcher window: separate popup window id `launcher` (frame none, floating level, transparent, no taskbar, 712x562, centered, restore bounds, close on Escape/blur) shown only when `desktopAvailable && quickSearchEnabled && floatingLauncher && launcherOpen`.

## 14. Drag-and-drop coordinator (`dragDrop.ts`) — G, S

File drag: `ActiveFileDrag{windowId, paths, dirPaths, primaryName, sourcePane, mode copy|move, fromSidebarShortcut?, fromShelf?, x, y}`; registered drop targets per window `{id, kind folder|tab|sidebar|pane|shelf|favorites|tab-bar|tag|tags-tab, priority, ref, getDestPath(), getLabel()}` measured at drag start and re-measured (16 ms debounce) when targets mount; hit-test sorted by priority desc; `canDropOnTarget` rules (no drop onto self/descendant/own parent, archives only to real dirs, shelf/tag accept any non-virtual non-archive path, favorites/tab-bar need at least one dir, sidebar shortcuts cannot drop onto favorites/sidebar). Mode = copy if Ctrl held else move (`updateFileDrag(x,y,copy)`). Dragging outside the window bounds (+-4 px) for local non-sidebar items hands off to an OS drag (`OsShell.startExternalFileDrag(paths)`), refreshes all windows on success, and ignores a self-drop for 500 ms. Drop outcomes: folder/pane/sidebar -> `dropEntriesToFolder`; shelf -> `addPathsToShelf`; favorites -> `pinFolderPaths(dirPaths)`; tab-bar -> `openFolderPathsInTabs(dirPaths)`; tag -> `tagPathsWithColor`; tags-tab -> hover only. Esc cancels. Observables: `activeFileDrag`, `isDraggingFolders`, `isFileDragFromSidebar`, `isDraggingForShelf`, `hoveredDropTarget`, `isDropTargetHovered(id)`, `isPathBeingDragged(path)`.
Tab drag: `ActiveTabDrag{windowId, sourceTabId, title, x, y, shiftKey}`; hit-test resolves to `reorder` (insert index + left/right indicator), `tab` (split-with-tab after 400 ms dwell within 8 px, or immediately with Shift; edges of 14 px / 15% excluded), `workspace` (drop over file area of a different active tab: left/right half = dual pane side), `other-window` (screen-space hit in another window, +-8 px), `detach-window` (outside window by >24/32 px or y beyond tab bar +44, only if source window has >1 tabs); drop actions: `reorderTab`, `mergeTabIntoDualPane`, `moveTabToWindow`, `moveTabToNewWindow(pos = origin + cursor - (100,20))`. Pane-header drag (dual pane): `ActivePaneDrag{windowId, sourcePane, title, x, y}`; targets `tabbar` (y <= tab-bar bottom + 24, min 60: detach pane to new tab via `splitPaneToNewTab`) and `swap` (other half of workspace: `swapDualPanes`). Indicators exposed: `isTabBeingDragged`, `isTabSplitDropHovered`, `tabReorderIndicator`, `workspaceSplitDropSide`, `workspaceSwapDropSide`, `isTabDetachToWindowHovered`, `isCrossWindowTabDropHovered`, `isPaneBeingDragged`, `isTabBarDetachHovered`. `cleanupWindowDragRefs(win)`.

## 15. Persisted key summary

| Key | Content | Writer |
|---|---|---|
| explorer.prefs.v1 | all prefs (1.1) | every setter |
| explorer.folderLayouts.v1 | per-folder view/sort/group | folder layout setters |
| explorer.session.v1 | open tabs (primary window) | debounced 150 ms + quit flush |
| explorer.tags.v1 | tags map | tag actions |
| explorer.quicksearch.mru.v1 | launcher MRU | on every launched item |
| explorer.updater.lastSeenVersion.v1 | last seen app version | post-update check |
| explorer.updater.pendingReleaseNotes.v1 | notes to show after update | before install |
| (window bounds) | primary window bounds (`restoreBounds`) | framework; port: myzig window state persistence |
| (logs) | `logger.ts` file log dir (`getLogDirPath`, `getRecentErrorLogs`) | logger |

Not persisted: clipboard, undo/redo, shelf, details-pane open, quick look, selection, search queries, archive passwords, folder-size cache, git caches, launcher query.

## 16. App runtime (`AppRuntime.ts`) summary — side-effects to port

* On lifecycle -> active: refresh OS clipboard files, drives (>=2 s apart), and if previously `background` bump all windows' refresh tick.
* Effects: `syncDirWatchers`, `syncGitWatchers` (paused when background), `syncQuickSearchLifecycle`.
* Background idle (lifecycle background and launcher closed): `QuickSearch.setIdle(true)`; after 5 s `trimSystemIconCache`, `DiskTree.pruneIdleScans(1800)`, `OsShell.trimMemory()`.
* Tray (only when minimizeToTray): quit mode explicit; tooltip/badge from updater state; menu: Open app, New window (Ctrl+N), Quick launcher (Alt+Space, only if quickSearch enabled), separator, update item (see 12), Settings, separator, Quit.
* Application events: `reopen`, `secondInstance`, `quitRequest` (-> `requestAppQuit` confirm if busy), `quit` (flush session, stop watchers, cleanup jobs, cancel updater, release shell menus).
* Startup: install global error logger, apply appearance, prewarm common system icons, schedule startup update check.
