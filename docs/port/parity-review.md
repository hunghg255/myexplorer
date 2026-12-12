# myexplorer vs VeloFiles: independent parity review

Date: 2026-12-12. Reference: `/home/user/velofiles-ref`. Port: `/home/user/myexplorer` (Zig 0.17, myzig).

Method: I built the checklist from the reference (README feature bullets and shortcut table, `src/app/ExplorerKeymaps.tsx`, `src/store/prefs.ts`, `src/components/settings/**`, the file-list, shell and sidebar context menus, and the dialogs in `App.tsx`). Each item was checked against code reachable from `src/main.zig` and `src/ui/root.zig`. Code in `core/` that no UI or glue path calls counts as MISSING. Port comments, README and the other `docs/port/*` files were not used as evidence.

Runtime checks: `zig build test` (exit 0, pass) and `zig build` (exit 0). I ran the real app headless on Linux with `--myzig-snapshot` and `--myzig-script` against a temp folder holding sub1, sub2, arch.zip, bundle.tar.gz, code.js, data.csv, notes.md, pic.png and readme.txt. The snapshots are `/tmp/claude-0/s/298432262210/scratchpad/review-*.png`. Wine crashes in this environment, so I could not run the Windows build. Windows-only behaviour was judged from code alone and is marked WIN.

Status key:
- DONE: a reachable path implements it.
- PARTIAL: present but incomplete or defective.
- MISSING: no reachable path.
- BROKEN: reachable but does not work.
- WIN: Windows-only. The code is present but could not be verified here.

## 1. Summary

| Area | Items | DONE | PARTIAL | MISSING | BROKEN | WIN |
|---|---|---|---|---|---|---|
| README features | 52 | 34 | 7 | 3 | 0 | 8 |
| Keyboard shortcuts | 22 | 22 | 0 | 0 | 0 | 0 |
| Settings options | 42 | 35 | 0 | 0 | 1 | 6 |
| Context-menu items | 38 | 26 | 2 | 6 | 0 | 4 |
| Dialogs / views | 15 | 11 | 4 | 0 | 0 | 0 |
| **Total** | **169** | **128 (76%)** | **13 (8%)** | **9 (5%)** | **1 (0.6%)** | **18 (11%)** |

Counting only the items that can be checked here (151): 85% DONE, 9% PARTIAL, 6% MISSING, 0.7% BROKEN. If PARTIAL counts as half, parity is about 89%.

Overall the port is broad and close to complete. Every reference shortcut is bound, and every reference preference has a UI row. The main gaps are a few menu entries (Quick Look, archive variants, blank-menu Undo/Redo), tab-drop-to-split, taskbar progress and inline media playback. The serious problems are correctness bugs: a probable hang at exit on Windows, a data-loss path in cross-drive overwrite moves, and the Linux trash fallback overwriting earlier items.

## 2. Checklist

### 2.1 README features

| # | Feature | Status | Evidence (port) |
|---|---|---|---|
| F1 | Pin tab / duplicate tab | DONE | `ui/shell/title_bar.zig` tab menu; review-33-tabmenu.png |
| F2 | Drag a tab out to detach it into a new window | DONE | `ui/shell/title_bar.zig:71` |
| F3 | Restore session at startup | DONE | `app/tabs.zig:145`, pref `restore_tabs_on_startup` |
| F4 | Reopen closed tab (Ctrl+Shift+T) | DONE | `ui/shell/keymap.zig:57` |
| F5 | Home overview | PARTIAL | Renders, but the Favorites section leaves an empty gap and the status bar is blank (review-10-newtab.png) |
| F6 | Multi-window with independent state (Ctrl+N) | DONE | `ui/shell/keymap.zig:56` calls `ex.openWindow` |
| F7 | Details / Grid (XL, L, M, S) / Columns / Compact views | PARTIAL | All present (review-19, -20, -30). In Columns view the rightmost column is clipped instead of scrolled into view (review-20-columns.png) |
| F8 | Group by Name / Date / Type / Size | DONE | `ui/shell/command_bar.zig:168` (Sort menu) |
| F9 | Per-folder layout memory (view, icon size, sort, group) | DONE | Per-folder layout state read in `command_bar.zig:176` (code only) |
| F10 | Dual Pane toggle (Alt+Shift+P) | DONE | `keymap.zig:74`; review-11-dual.png |
| F11 | Drop a tab onto a tab or a workspace half to split | MISSING | Split is offered only from the tab menu. No drop target in `title_bar.zig` or `files.zig` |
| F12 | Swap / sync panes, detach back | DONE | `ui/files/files.zig:166-202` |
| F13 | Tab switches the active pane | DONE | `keymap.zig` (`.tab` when `dual_pane`) |
| F14 | File Shelf (Alt+Shift+S) with batch copy/move/compress | DONE | `keymap.zig:90`; review-25-shelf.png |
| F15 | Address bar live autocomplete plus Tab longest-common-prefix | DONE | `app/autocomplete.zig:113`, wired at `ui/shell/address_bar.zig:90` |
| F16 | Live directory auto-refresh | DONE | `core/fs/watch.zig:194` via `jobs.submit` (bug B1 at shutdown) |
| F17 | Folder size calculation (on demand / automatic) with cache | DONE | pref `auto_calculate_folder_sizes`, Details view |
| F18 | Git status badges, branch pill, live watch, Git settings | DONE | `core/git/*`, `ui/settings/git.zig` (code only, no repo exercised) |
| F19 | Cloud drive and WSL sidebar discovery | WIN | Registry / CfApi code. On Linux the sidebar shows only "Root ()" |
| F20 | Quick Look (Space), step with Left/Right | DONE | `keymap.zig` Space binding, `ui/quicklook/modal.zig` (the script cannot type a space, so not exercised) |
| F21 | Quick Look: code/text, Markdown, CSV/TSV, images | DONE | `ui/quicklook/bodies.zig:129` markdown, `core/preview/table.zig` |
| F22 | Quick Look: inline audio/video playback | MISSING | `ui/quicklook/media.zig:1-4` shows only a poster and "Open externally" ("myzig cannot play") |
| F23 | WinRT PDF multi-page preview | WIN | `ui/quicklook/media.zig` PDF pages |
| F24 | 3D models (stl/obj/glb/gltf) in Quick Look and Details | DONE | `core/preview/model/*`, `ui/quicklook/model_view.zig` (code only) |
| F25 | Properties (Alt+Enter) with SHA-256 | DONE | `keymap.zig:89`; review-24-props.png |
| F26 | Browse archives as folders (zip, 7z, 3mf, tar.*, rar) | PARTIAL | zip and tar.gz verified (review-06, -07). `.3mf` gets no Browse menu item (`ui/files/menus.zig` `archiveItems`) |
| F27 | Archive inner files: Quick Look, open externally, selective extract, drag-out | PARTIAL | Selective extract present ("extractSelected"). The archive-inner menu has no Quick Look and no Open externally |
| F28 | Dedicated .3mf inspector | DONE | `ui/quicklook/state.zig`, `panel.zig` (code only) |
| F29 | Async compress/extract with banner and cancellation | DONE | `ui/banners/banners.zig`, `glue/archive_ops.zig` |
| F30 | Windows taskbar progress | MISSING | `app/transfers.zig:245` `taskbar()` is computed but only tests call it. No caller in `ui/` or `glue/` |
| F31 | Opt-in Disk Space Analyzer launched from command bar, menus, launcher | DONE | pref `disk_tree_enabled`; menu "analyzeFolderSpaceMenu"; review-13-disktree.png |
| F32 | Scanner worker presets | PARTIAL | Available only in Settings. No preset control in the analyzer toolbar (review-13) |
| F33 | Treemap, category pills, metrics, sorts, views | DONE | `ui/disktree/*`; review-13 |
| F34 | Quick Launcher (Alt+Space) | DONE | `keymap.zig:42`, `ui/launcher/launcher.zig` (not exercised: the script cannot send alt+space) |
| F35 | Launcher pinyin / acronym / prefixes / calculator | DONE | `core/search/matcher.zig:14`, `pinyin.zig`, used by `core/search/apps.zig:84` through `glue/search_glue.zig` |
| F36 | In-app global search (Ctrl+K) | DONE | `keymap.zig`; on Linux it returns no results, as expected without the index (review-22) |
| F37 | Background index service (MFT/USN) | WIN | `core/search/volume.zig` |
| F38 | Global wake hotkey plus tray | WIN | `glue/services.zig:96`, `glue/tray_glue.zig` |
| F39 | Concurrent transfers with Pause/Resume/Cancel | DONE | `core/fs/transfer.zig`, banners |
| F40 | Backup-swap conflict resolution with Overwrite / Skip / Keep both / Apply to all | PARTIAL | Works (review-27b), but has a counter off-by-one (B5) and a data-loss path (B2) |
| F41 | Undo/Redo stack (Ctrl+Z / Ctrl+Y) | DONE | `app/history.zig`, `keymap.zig` |
| F42 | Delete / Recycle Bin with progress banners | PARTIAL | Works on Windows by code. The Linux fallback overwrites earlier items and writes no `.trashinfo` (B3, review-26) |
| F43 | Drag-and-drop to folders, tabs, panes, shelf, sidebar, tab bar | WIN | `core/shell/drag.zig`, `platform/win32/ole_drag.zig` |
| F44 | Batch Rename (F2 on 2+ items) with 4 modes and collision preview | DONE | `ui/dialogs/batch_rename.zig`; review-29-batch.png |
| F45 | In-app Recycle Bin view (trash://) | DONE | `ui/trash/*`; review-21-trash.png ("Original location" is wrong on Linux, see B3) |
| F46 | Colored file tags preserved across moves and undo | DONE | `ui/files/menus.zig:59`, sidebar Tags |
| F47 | Quick Access import | WIN | glue shell code |
| F48 | Native shell icons and Open with | WIN | menu "openWith", shell icons |
| F49 | Terminal (Ctrl+`) / VS Code actions | DONE | `keymap.zig` Ctrl+`; menu "openInTerminal" and "openInVsCode" |
| F50 | Whole-app updates, What's New, stale-service prompt | DONE | `glue/updater_glue.zig:172`, `ui/settings/about.zig:136` (code only) |
| F51 | en / zh-CN localization | DONE | `src/i18n/en`, `src/i18n/zh` |
| F52 | Mica / Mica Alt backdrop, 4 themes, 6 accents | WIN (backdrop) / DONE (themes) | `ui/root.zig:44`, `ui/settings/appearance.zig:62` |

Note: F52 is counted as WIN in the summary table.

### 2.2 Keyboard shortcuts (README table plus ExplorerKeymaps.tsx)

All are in `src/ui/shell/keymap.zig`. Lines are absolute.

| Shortcut | Status | Line |
|---|---|---|
| Alt+Space (launcher) | DONE | 42 |
| Alt+Left / Alt+Right / Alt+Up | DONE | 46-48 |
| F5 / Ctrl+R | DONE | 49 |
| Ctrl+N | DONE | 56 |
| Ctrl+Shift+T / Ctrl+T / Ctrl+W | DONE | 57-59 |
| Ctrl+K | DONE | 63 |
| Ctrl+L | DONE | 32 |
| Ctrl+F | DONE | 37 |
| Ctrl+Shift+N | DONE | 69 |
| Ctrl+, | DONE | 73 |
| Alt+Shift+P | DONE | 74 |
| Escape chain (rename, drag, path edit, search, selection) | DONE | 76 (`escape`) |
| Ctrl+` | DONE | 79 |
| F2 (inline rename / batch rename) | DONE | 84 (verified with `key:f2`, review-14c) |
| Alt+Enter | DONE | 89 |
| Alt+Shift+S | DONE | 90 |
| Ctrl+Shift+C | DONE | 91 |
| Ctrl+C / Ctrl+X / Ctrl+V | DONE | 92-94 (verified, review-15, -16) |
| Ctrl+Shift+Z / Ctrl+Y / Ctrl+Z | DONE | 95-96 |
| Ctrl+A | DONE | 97 |
| Shift+Delete / Delete | DONE | 98-102 (verified, review-17) |
| Shift+F10 (context menu), Space (Quick Look), Backspace (parent), Tab (switch pane) | DONE | 105-122 (Backspace verified, review-28c) |

### 2.3 Settings options (prefs.ts, settings/**)

Every reference preference has a field in `app/prefs.zig:96-153`, is persisted in `app/persist.zig` and has a UI row in `ui/settings/*.zig`.

| Setting | Status | Evidence |
|---|---|---|
| Minimize to tray | WIN | `ui/settings/general.zig:27`, `glue/services.zig:159` |
| **Single window mode** | **BROKEN** | Row at `general.zig:50`. The pref is never read: `main.zig:202-226` `onSecondInstance` always opens a tab in `slots[0]` (B4) |
| Default open location | DONE | `general.zig:72`, `app/tabs.zig:145` |
| Restore tabs on startup | DONE | `app/tabs.zig` |
| Launch at login | WIN | `launch_at_login` |
| Language | DONE | general section |
| Theme | DONE | appearance (review-12-set-Appearance) |
| Accent | DONE | appearance |
| Window backdrop | WIN | `appearance.zig:62`, `main.zig:234` |
| Font family | DONE | appearance |
| Font size | DONE | appearance |
| Icon style | DONE | appearance |
| Compact view | DONE | appearance / View menu |
| Show hidden files | DONE | files section |
| Show file extensions | DONE | files section |
| File tags enabled | DONE | `ui/settings/files.zig:25`; consumers in `menus.zig:59`, `sidebar.zig:35` |
| Auto-calculate folder sizes | DONE | files section |
| Pinned shell verbs | WIN | `ui/settings/files.zig:54`, `glue/shell_menu.zig` |
| Quick search enabled | DONE | `ui/settings/tools.zig` |
| Global hotkey enabled | WIN | `tools.zig` |
| Global hotkey combo | WIN | `tools.zig:154` |
| Floating launcher | DONE | `tools.zig:109`, `glue/launcher_window.zig:32` |
| Disk tree enabled | DONE | verified by enabling it, review-13 |
| Disk tree metric / sort / show hidden / apparent size / depth / worker preset (6 rows) | DONE | `ui/settings/tools.zig` (review-12-set-DiskSpaceAnalyzer) |
| Git status enabled, live watch, executable path, clean badge, ignored badge, status-bar branch, scan child repos, local drives only, timeout, max child repos, max concurrency (11 rows) | DONE | `ui/settings/git.zig` (review-12-set-Git) |
| Auto-download updates | DONE | `about.zig:136` |
| Shortcuts reference page | DONE | review-12-set-Shortcuts |

### 2.4 Context-menu items

File / folder menu (`ui/files/menus.zig`):

| Item | Status | Note |
|---|---|---|
| Open / Open with default app / Open in new tab / Open in new window | DONE | |
| **Quick Look** | **MISSING** | The reference file menu has it. The port has no such item (review-03-ctxmenu.png) |
| Cut / Copy / Paste here | DONE | |
| Rename / Batch rename | DONE | |
| Copy path / Copy folder path | DONE | |
| Add to shelf | DONE | |
| Tags submenu | DONE | |
| Pin / unpin favorites | DONE | |
| Copy / move to other pane | DONE | |
| Analyze folder space | DONE | |
| Properties | DONE | |
| Move to Recycle Bin / Delete permanently | DONE | |
| Open with... | WIN | |
| Open file location | DONE | |
| Run as administrator | WIN | |
| Set as desktop wallpaper | WIN | |
| Open in terminal / VS Code | DONE | |
| Pinned and native shell verbs | WIN | `glue/shell_menu.zig` |
| Compress to zip / Compress as... | DONE | |

Archive and archive-inner items:

| Item | Status | Note |
|---|---|---|
| Browse archive | PARTIAL | Hidden for `.3mf` |
| Browse in new tab | MISSING | |
| Extract here / Extract to... | DONE | |
| Extract to other pane | MISSING | |
| Extract selected (inner) | DONE | |
| Quick Look (inner) | MISSING | |
| Open externally (inner) | MISSING | |

Blank-area menu:

| Item | Status | Note |
|---|---|---|
| View / Sort submenus | DONE | |
| Group by | PARTIAL | Only in the command-bar Sort menu (`command_bar.zig:168`), not in the blank menu |
| New folder / New text file | DONE | review-31-new.png |
| Paste here | DONE | |
| Refresh | DONE | |
| **Undo / Redo** | **MISSING** | No undo/redo item in `menus.zig` |
| Copy folder path / Open in terminal / Analyze / Properties | DONE | |

Sidebar and tab menus:

| Item | Status | Note |
|---|---|---|
| Drive menu | DONE | review-32 |
| Favorite menu (unpin, open in new tab) | DONE | |
| Tag menu | DONE | |
| Tab menu (pin, duplicate, close others, split, move to new window) | DONE | review-33 |
| Treemap context menu | DONE | `ui/disktree` |

### 2.5 Dialogs and views (App.tsx)

| View | Status | Note |
|---|---|---|
| Settings | DONE | review-08, review-12-* |
| Properties | DONE | review-24 |
| Batch Rename | DONE | review-29 |
| Conflict dialog | PARTIAL | Shows "Conflict 2 of 1" (B5, review-27) |
| Archive extract dialog | DONE | `ui/dialogs/archive.zig` |
| Delete-permanently confirm | DONE | `ui/dialogs/dialogs.zig` |
| Quick Look modal | PARTIAL | No audio/video playback (F22) |
| Details pane | PARTIAL | Markdown shows as raw text ("First 8 KB", review-18b), although Quick Look renders it |
| Disk Space Analyzer view | DONE | review-13 (text says "1 files") |
| Recycle Bin view | DONE | review-21 |
| Home view | PARTIAL | Gap and empty status bar (F5) |
| Quick Launcher (inline and floating) | DONE | `ui/launcher/launcher.zig` |
| Global search results | DONE | review-22 |
| Banners / toasts | DONE | `ui/banners` |
| What's New / update prompts | DONE | `ui/settings/about.zig` |

## 3. Bugs

| # | Severity | Location | Scenario |
|---|---|---|---|
| B1 | CRITICAL (Windows; found by code reading, not reproduced) | `src/main.zig:67-71` (`shutdown` calls `jobs.deinit` while watchers still run), `src/core/jobs.zig:60-64`, `src/core/fs/watch.zig:106`, `src/core/git/watch_win.zig:126` | Directory watchers and the git watcher are `jobs.Job`s on the `std.Io` group. They block in `WaitForMultipleObjects(..., INFINITE)` on a stop event that is set only by `Watcher.deinit` / `setWatchedDirs`. Those run in `Explorer.destroy`, which a defer runs *after* `jobs.deinit`. `Win.deinit` (`glue/window.zig:96`) does not clear watched dirs either. `group.cancel` interrupts only `std.Io` syscalls, not raw extern waits, so it waits forever. Result: closing the last window with any folder open leaves a zombie process. That process still holds the single-instance lock, so the next launch hands its command line to a dead loop and no window appears. |
| B2 | HIGH (data loss) | `src/core/fs/copy.zig:179-190` (`movePath`) combined with `:209-220` (`executeTarget`) | Move a folder from drive C: to D: and choose Overwrite. The existing `dst` is renamed to a backup, then `copyTree` completes, then `removePath(src)` fails partway because one source file is locked. The catch block deletes the complete copy at `dst` and restores the old backup. Source files already deleted by `removePath` are now gone everywhere. Without Overwrite, the same failure leaves a full `dst` and a partial `src`, so nothing is lost. Fix: once `copyTree` has succeeded, treat a source-removal failure as a warning, not a rollback. |
| B3 | MEDIUM (data loss, Linux/XDG fallback; reproduced) | `src/core/shell/trash_job.zig:120-131` | Delete `data.csv`, create a new `data.csv`, then delete it. `Io.Dir.rename` to `Trash/files/data.csv` silently replaces the first trashed file (review-26-trash-collide.png). No unique name is chosen and no `info/*.trashinfo` is written, so the Trash view shows the Trash folder as "Original location" and Restore cannot return items to where they came from. |
| B4 | MEDIUM | `src/main.zig:202-226`; pref `single_window_mode` (`app/prefs.zig:123`) has no reader | The reference (`store/windows.ts:207-240`) opens a new *window* for a second launch when single-window mode is off, which is the default, and uses the active window when it is on. The port always opens a tab in `slots[0]`, which is the first window and not the most recent one. With no target it only shows `slots[0]` and never opens a new window. The setting toggle changes nothing. |
| B5 | LOW | `src/ui/shell/overlays.zig:242` vs `src/app/transfer_flow.zig:145,157` | `p.seen` is already incremented before the ask (1-based), and the overlay adds 1 again. One conflict displays "Conflict 2 of 1" (review-27-conflict.png). The archive path (`glue/archive_ops.zig:370`) passes a 0-based index, so a fix has to bring both callers to one convention. |
| B6 | LOW | `src/core/fs/transfer.zig:102,109` | In pass 1, an error from `checkpoint`, `measure` or path join sets the state to `.cancelled` with no message, so an unreadable source looks like a user cancel. `fail()` (`:77`) treats only `error.Cancelled` as a cancel, so `std.Io`'s `error.Canceled` shows as "failed". One failing item also stops all remaining items. |
| B7 | LOW | `src/core/fs/copy.zig` `copyTree` / collect (uses `statFile`, which follows links) | Copying a folder that contains a symlink or junction pointing at an ancestor recurses until the path is too long or the disk is full. `delete_job.zig` handles reparse points correctly, but copy does not. |
| B8 | LOW | `src/app/history.zig` ~`:312-355` (`twoPhaseRename`) | `a.print(...) catch ""` gives an empty temp name on OOM, so the rename targets "" and fails. Rollback still runs, so this is cosmetic. Otherwise rollback is correct. |
| B9 | LOW | toast paths in `glue/*_ops.zig` (raw `@errorName`) | A failed rename showed a toast reading "OpenFailed" (review-14-rename.png): an untranslated internal error name. |
| B10 | LOW | `src/core/archive/names.zig` (`safeJoin`) | Zip-slip through `..`, absolute paths, drive letters and `:` is blocked, and extraction returns `UnsafePath`. However, a symlink that already exists inside the destination folder is followed when writing. This needs a hostile destination, so it is weak. |

Reviewed with no concrete bug found: `core/fs/registry.zig` (job ids and locking), `core/fs/delete_job.zig`, `history.zig` rollback, and COM refcounting in `platform/win32/ole_drag.zig`, `progress_sink.zig`, `core/shell/recycle_win.zig:225-275` and `core/shell/drag.zig:95-140`.

A related shutdown risk: after `jobs.deinit` sets `io_global = null`, `jobs.submit` runs the job on the calling thread and posts `done` to a main queue that nobody drains. Any job submitted during the defers that follow (for example by a watcher or service teardown) will never run its `done`, which can leak memory.

## 4. Visual defects (from snapshots)

1. Sidebar drive label "Root ()" has empty parentheses on Linux (review-01 and all others).
2. The Home tab has an empty gap under Favorites, and the status bar is empty on Home (review-10).
3. Disk Space Analyzer summary says "1 files" (plural), and its status bar is empty (review-13).
4. Columns view clips the rightmost column instead of scrolling it into view (review-20).
5. Dual pane drops the Type column in the narrower panes with no way to get it back (review-11).
6. Toast overlaps the shelf's "Move here" button (review-25).
7. In the Ctrl+K empty state, the title is centered but the description is left-aligned (review-22).
8. View menu: icon and check-mark columns are misaligned between items (review-30).
9. The Recycle Bin view shows code.js with a generic icon while the file list shows a JS icon (review-21).
10. Raw error name "OpenFailed" in a toast (review-14).
11. "Conflict 2 of 1" (review-27).

## 5. Prioritized fix list

1. B1: stop all watchers (fs dir watch and git watch) before `jobs.deinit`. Set their stop events in `Win.deinit` / `shutdown`, or make `Explorer.destroy` run first. Add a test that `shutdown` returns while watchers exist.
2. B2: in `movePath`, after `copyTree` succeeds, do not let a `removePath(src)` failure trigger `executeTarget`'s rollback. Report a partial-move warning instead.
3. B3: in the XDG trash, pick a unique name and write `info/<name>.trashinfo` (Path and DeletionDate) so Restore works.
4. B4: implement `single_window_mode` the way `store/windows.ts` does: new window when it is off, most recently active window when it is on.
5. Add Quick Look to the file and archive-inner context menus, and add Open externally for archive-inner files.
6. Wire `transfers.taskbar()` into the Windows taskbar (ITaskbarList3) from the frame loop.
7. Implement dropping a tab onto a tab or a workspace half to split (F11).
8. B5: use one convention for the conflict index (0- or 1-based) in `transfer_flow`, `archive_ops` and `overlays`.
9. Archive menu: Browse for `.3mf`, Browse in new tab, Extract to other pane.
10. Blank-area menu: add Undo/Redo and Group by.
11. B6: report pass-1 errors as failures with a message, and map `error.Canceled` to cancelled.
12. B7: do not follow symlinks or junctions in `copyTree` collect; copy the link itself.
13. B9: map error names to localized messages in toasts.
14. Details pane: render Markdown as Quick Look does. Analyzer toolbar: add a worker-preset control.
15. Visual defects in section 4 (Root label, Home gap, plurals, Columns scroll, toast placement, menu alignment).
16. F22: inline audio/video playback, if myzig gains a media backend. Until then, document it as a known gap.
