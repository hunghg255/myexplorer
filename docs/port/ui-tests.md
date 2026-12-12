# Existing tests and the behaviors they cover

Reference tests (`/home/user/velofiles-ref`): NSH `nsh/test` E2E style (`open(APP_ENTRY, DESKTOP)` with mocked backends: `app.keyboard.press`, `app.type("id:...")`, `app.click`, `app.waitFor("id:...")`, window/clipboard/FS fakes) plus pure unit tests. 24 test files, about 135 test cases. Shared helper `tests/testHelpers.ts`: `DESKTOP = {1200x800, platform windows}`, `enterFolder(app, path)` = Mod+L, wait `id:path-input`, Mod+A, Backspace, type, Enter.

## Porting approach
- Pure logic tests -> Zig `test` blocks beside the module (std.testing): format, archivePath, batchRename, pathAutocomplete, listSources, store reducers (actions, updater, tabs, undo).
- UI/E2E tests -> `ui.Tester` (docs/ui/testing.md; `src/ui/tester.zig`): `t.init(gpa, .init(&state, App.view), .{ .width = 1200, .height = 800 })`, `clickText`, `doubleClick`, `rightClick`, `drag(x1,y1,x2,y2)`, `typeText`, `key(.enter)`, `shortcut(.{ .key = 'l', .ctrl = true })`, `hasText`/`findText`, `settle(2)`, `advance(s)`, `t.clipboard`, `resize`. Our app views take a `*Backend` interface (vtable) so tests inject an in-memory fake file system (same role as the NSH mocks); build one shared `FakeFs`, `FakeShell`, `FakeGit`, `FakeQuickSearch`, `FakeUpdater`, `FakeClock`.
- NSH ids (`id:path-input`) map to stable labels or ids; keep every `testID` from ui-screens.md as an `ui.id` string so tests can find nodes through `t.ctx.nodes`.
- Gaps in Tester vs. reference tests: no OS-level multi-window harness (use two Tester instances sharing global stores), no real OLE drag; use `drag()` on internal drop targets and unit-test the external-drag hand-off decision (pointer left window bounds) as a pure function.

## 1. App.test.tsx (15)
1. Renders explorer shell and lists current project files (layout smoke: tab bar, address bar, sidebar, list, status bar).
2. Filters files in the current folder and switches view modes (search input, details/grid/columns toggles).
3. Selects a file and inspects it in the details pane.
4. Opens a new Home tab and closes it.
5. Moves to Recycle Bin without confirmation while permanent delete asks confirmation.
6. Pins and unpins the current folder in Favorites.
7. Opens Properties via Alt+Enter and computes SHA-256.
8. Keyboard arrow navigation and Shift range multi-selection.
9. Auto-refreshes the open folder when files are created or deleted externally (directory watch).
10. Autocompletes folder paths in AddressBar with Tab, arrows and Enter.
11. Opens Recycle Bin view, filters trashed items, restores a trashed file.
12. AddressBar toggles between folder filter and full-disk search.
13. Independent windows with Ctrl+N, closing secondary windows cleanly, Single Window toggle.
14. Re-launch while hidden in tray restores one window, not two.
15. Parses Explorer `/select` CLI arguments and selects the target file on cold start.

## 2. tests/viewsAndTabs.test.tsx (15)
Dual pane toggle; reopen closed tabs (Ctrl+Shift+T), startup restore setting and saved session restore; long unbroken filenames constrained in Grid cards; per-folder remembered view mode and sort (default Details); CommandBar View menu (icon sizes, compact, show extensions) and Sort Group by per folder; independent dual-pane navigation, inline path editing, per-pane views, sync, swap; dragging a top tab onto another tab or workspace half splits into dual pane and detaches back; context menu quick-action bar, type-specific actions, More options shell extensions; Sidebar This PC rows fill row height and handle rapid edge clicks; TruncatedText tooltip only when truncated; long hyphenated/underscored names bounded single-line in Details; `formatBytes` Windows truncation and Home/Sidebar drive capacity localization and refresh; AddressBar collapses overflowing breadcrumbs into dropdown and caps long names; marquee drag-selection in Details and Grid with modifier modes; tab context menu Pin, Duplicate, Close left/right/other/all unpinned, Ctrl+Shift+T.

## 3. tests/fileOps.test.tsx (13)
Ctrl+Z/Ctrl+Y undo/redo for rename and copy; colored tags (assign, filter via sidebar Tags view, `tag:red` in Launcher); tags move to the other pane and restore on undo/redo; partially completed cut can be undone, redone and retried for remaining files; retry of a partially blocked move undo skips already restored files; cutting a folder keeps nested tags at the collision-resolved destination; copy/move name conflicts with Overwrite, Skip, Keep both, Apply to all; batch rename with F2, live preview, Ctrl+Z/Ctrl+Y; drag files into a subfolder (move and Ctrl-copy) and across tabs with Undo; on-demand folder size calculation, sort by size, auto-calculate setting; warning before permanent delete when Recycle Bin reports item too large; non-blocking delete progress banner with cancel mid-delete; hand-off to native OLE external drag when the pointer leaves the window.

## 4. tests/archivesAndPreview.test.tsx (8)
Quick Look via Space on Markdown and code with Wrap toggle; audio/video native players in Quick Look; DiskTree tab analysis, drill-in, largest files; async compress/extract with progress banner cancellation; browse `.zip`, `.7z`, `.3mf` as virtual folders with Quick Look and selective extract; `.tar.gz`/`.tar.xz` read-only browse; extract-here destination conflicts (Cancel, Skip, Keep both, Overwrite); password-protected ZIP/7z for compress, browse, extract.

## 5. tests/settingsAndLauncher.test.tsx (13)
Settings tab search, file icon style, theme, accent switching; Quick Launcher floating popup window: search apps, evaluate math, close; toggles for Launcher add-on, floating window, tray; auto-detect Simplified Chinese system locale (zh-Hans-CN, zh-CN); live language switch en <-> zh; bundled Noto Sans SC default, system fonts enumeration, live font size scaling; About: auto-download toggle, manual update check, Sidebar update button, Release Notes modal; What's New modal auto-opens once after upgrade; localized zh release notes aligned with CHANGELOG and upright body text; logs folder in About and structured error formatting; tray badge/tooltip/menu action per updater state; Launch at login switch hydration across Settings re-entries and external sync; `AbortSignal` passed to downloadUpdate, AbortError handled without error banner, retry.

## 6. tests/p1Productivity.test.tsx (5)
File Shelf collects across folders, Copy here, Move here with auto-clear; TransferProgressBanner pause/resume/cancel; dragging the active tab below the tab bar detaches it to a new window; Sidebar renders Cloud Drives and WSL distributions, navigates on click, hides when empty; folder drag to Favorites and color Tags, and dragging from Favorites to tab bar and tabs.

## 7. tests/gitStatus.test.tsx (3)
Git settings section, StatusBar branch pill, parameter adjustment, clear cache; graceful degradation without Git CLI; live scan of a real repository via the native git module (integration: needs real `git` in the Zig test, gate behind an env check).

## 8. src/store/actions.test.tsx (3)
Per-window notices, conflict prompts, concurrent transfer queues with orphan fallback; batch tab close respecting pinned tabs and cross-window tab merging; Downloads folder defaults to Group by Date modified, Sort by Date modified desc, overridable.

## 9. src/store/updater.test.tsx (3)
Cancel in-flight download via AbortSignal and recover for retry; startup silent check retries up to 2 times after transient failures; retry cap and cancellation of pending retry on cleanup.

## 10. Pure unit tests
- `src/format.test.tsx` (3): `file:` URL decoding (Windows paths, Chinese filenames, UNC); folders sorted by calculated size while uncached folders keep order; `displayEntryName` extension toggle and Explorer-like grouping (by name letter, date buckets, type, size ranges).
- `src/batchRename.test.tsx` (1): previews for replace, affix, numbering, case transforms, conflict detection (unchanged/ready/conflict/invalid statuses).
- `src/archivePath.test.tsx` (1): parse virtual archive paths (`archive://<archive>|<inner>`), parent navigation, breadcrumbs.
- `src/pathAutocomplete.test.tsx` (1): path draft parsing, suggestions (prefix before substring, limit 10), Tab completion with longest common prefix.
- `src/components/file-list/listSources.test.tsx` (2): flat details/grid list sources lazily index 25,000 entries with accurate hit-testing; grouped sources resolve group headers and entries by binary search.

## 11. Additional tests we should add (not in reference)
- Keymap table test: every binding in ui-keymaps.md fires its action in the stated context and not in blocked contexts (dialogs, inline rename).
- Preferences persistence round-trip (save/load defaults, validation clamps, folder layouts).
- Session restore (max 24 tabs, debounce), history/undo caps (50), transfer conflict resolution matrix.
- i18n: en/zh key and placeholder parity, system-locale matching.
- Theme: every accent x preset yields readable contrast (`accentInk`), no missing tokens.
- Rendering: `t.screenshot` baselines for light/dark, each accent, details/grid/columns.
