# UI screens and components (feature-parity spec)

Reference: `/home/user/velofiles-ref` (App.tsx, src/components/**). Store details are in `ui-state.md`; shortcuts in `ui-keymaps.md`; tokens in `ui-design.md`; strings in `ui-i18n.md`; tests in `ui-tests.md`.

myzig widget citations use `docs/ui/<file>.md` (under `/home/user/hunghg255/myzig`) and the source module in `src/ui/`. "GAP" marks something myzig lacks and we must build (collected again in section 30).

Legend for store modules: PREFS, TABS (per window), TAGS, SHELF, CLIP, UNDO, XFER (transfers), SIZES, GIT, LAUNCH, UPD, WIN, DRAG (see ui-state.md sections).

---

## 0. Window shell (App.tsx)

Layout (top to bottom), window default 1220x780, min 820x520, hidden native title bar (custom tabs in title bar), backdrop per PREFS (mica / mica-alt / solid). When backdrop != none, surfaces use alpha (background 65%, card 90%, sidebar 45%).

1. TopTabTitleBar (h 40)
2. AddressBar (h 44)
3. Horizontal split: Sidebar (fixed, visible=sidebarOpen, width=PREFS.sidebarWidth, min 196, max 340) | main panel (min 420)
4. Main panel (wrapped in AppErrorBoundary scope=workspace, "go home" recovery) switches on the active tab path:
   - `settings://` -> SettingsView
   - `trash://` -> TrashView
   - `disktree://<root>` -> DiskTreeView + TransferProgressBanner
   - otherwise: CommandBar (hidden for virtual views) + workspace split [FileListView left (min 260) | FileListView right (only when dualPane, min 260) | DetailsPane (fixed, visible=detailsOpen, width detailsWidth, min 220, max 380)], then ShelfPanel, ServiceUpdateBanner, TransferProgressBanner, StatusBar.
   - Overlay `tab-split-drop-preview`: dashed primary box with icon `columns-2`/`arrow-left-right` and text `app.dropSplitLeft` / `app.dropSplitRight` / `app.dropSwapPanes`, shown while a tab or pane header drag hovers the workspace halves.
5. Root overlays: ExplorerDialogs, BatchRenameDialog, TransferConflictDialog, FileDragGhost, PropertiesDialog, QuickLookModal (error boundary scope quick-look), QuickLauncherModal (scope launcher), ReleaseNotesModal, ToastStack.
6. A second window "launcher" (borderless popup) hosts the QuickLauncher when `floatingLauncher` is on.

Per-route side effects: inline rename is cancelled on tab/path change; window focus calls `WIN.setFocusedWindowId` and bumps git refresh seq.

myzig: `ui.split` (docs/ui/structures.md "Split views", `src/ui/split.zig`) with `.min`; sidebar/details widths persisted by the app from `sp.end().changed`. Window: `app.newWindow(.{ .title_bar = ..., title_bar_height = 40, frameless })` (`src/window_types.zig`), backdrop (`src/ui/backdrop.zig`; verify Mica support on Windows). GAP: max width on split pane (only `.min` is documented; clamp manually).

---

## 1. TopTabTitleBar

Layout: sidebar toggle IconButton (`panel-left`, selected=sidebarOpen) | tab strip | "+" new-tab round button | drag-grab region (window move) | window controls (system).
- Tab: h 32, rounded top, min width 96, max 196, gap 4. Contents: icon by type (settings, trash-2, linux, chart-pie, file-archive, columns-2 for dual pane, home, folder), title (dual pane: "Left | Right", or single name if the same), pin icon button when pinned (click = unpin), x close button when not pinned and tab count > 1.
- Overflow: tab strip becomes horizontal scroll with chevron-left/right buttons (scroll by max(192, 65% of strip)); active tab auto-scrolls into view (animated unless reduceMotion). Reserved widths: new-tab 30, drag handle 36, drop indicator 116, scroll buttons 56.
- Interactions: click selects; drag (> 8 px) starts tab drag (reorder indicators 3 px primary bars left/right via `tab-reorder-indicator-*`; dragged tab opacity 45%); drop on another tab merges as dual pane (Shift = immediate split); drop on workspace half = split into dual pane; drag below the bar detaches into new window (`tabs.dropDetachTab`), onto another window `tabs.dropMoveToWindow`, onto empty strip = `tabs.dropNewTab`. Tab drop-target highlight.
- Context menu: Split into current pane (eligible), Split into separate tabs (dual only), Pin/Unpin, Duplicate, Move to new window (> 1 tabs), Reopen closed tab (Ctrl+Shift+T), Close tab (Ctrl+W), Close other, Close to the left, Close to the right, Close all (pinned tabs are kept).
- External folder files dropped on the strip open folders as tabs.
- Store: TABS (`tabs`, `activeTabId`, pin/close/reorder/duplicate/merge/detach/reopen), WIN (move tab to window), PREFS.sidebarOpen.
- Backend: `Window.startDrag`/window controls, multi-window IPC.
- myzig: `ui.tabs` (`src/ui/tabs.zig`, docs/ui/structures.md "Tabs") gives a basic strip. GAP: closeable/pinnable/reorderable/draggable tabs with overflow scroll, per-tab icons and context menu, tab detach/merge drag; build as custom widget on `ui.dragdrop` (docs/ui/drag-and-drop.md) and context menu (docs/ui/menus.md). Window drag region: `title_bar_height` empty space moves the window (`window_types.zig`).

## 2. AddressBar (h 44)

Row: Back, Forward, Up, Refresh icon buttons (Alt+Left/Right/Up, F5; disabled per history), pill omnibar (h 32, rounded-full, border-input), search box, Dual-pane toggle (`columns-2`, Alt+Shift+P, selected state), Details-pane toggle (`panel-right`, selected).
- Omnibar view mode: Home icon button then breadcrumb. Layout algorithm `computeBreadcrumbLayout`: budget = width - 36 (min 120, default 520); ancestor max = min(148, max(64, 34% of budget)), current max = min(220, max(88, 52%)); chevron 16, button padding 18, overflow button 36; segments packed right-to-left, hidden leading segments go to a `...` menu with folder / hard-drive icons. Virtual views show icon + label (Settings, Home, Recycle Bin, Linux, DiskTree prefix, tag dot + title). Archive paths show breadcrumbs of `archive://` parts.
- Edit mode: click on empty region, or Ctrl+L. Input selects all on focus (timers at 32 ms); blur exits after 140 ms; Enter commits (selected suggestion else draft; a browsable archive file path becomes an `archive://` view); Escape cancels.
- Suggestions popup below omnibar: width clamp 320..680, rows h 28, icons hard-drive/folder-open/folder, header `addressBar.foldersAndDrives`, hint `addressBar.autocompleteHint`, max 10 rows. With no backslash typed: drives + recents; else directory children via `FileSystem.listDir` cached per dir + hidden flag, prefix matches before substring matches. Up/Down move the selection; Tab completes (longest common prefix, see `src/pathAutocomplete.ts`).
- Search box (hidden on settings/trash/disktree, and on home unless quick search): width 256 (quickSearch on) or 176; icon `search`, or `hard-drive` (primary) when scope is global; placeholder `addressBar.filterFolder` / `addressBar.searchAllDisks`; typing on Home switches scope to global; Enter or Down moves focus into results; Escape clears the query, then blurs; clear x button; scope pill ("Folder"/"Global", Ctrl+K tooltip) when quickSearch && not home.
- Store: TABS (path, history, search query/scope, `navigate`), PREFS (showHidden, quickSearchEnabled), LAUNCH/quick-search backend for global search.
- Backend: `FileSystem.listDir`, drives list, `QuickSearch.search`.
- myzig: `ui.breadcrumbs` (`src/ui/breadcrumbs.zig`, structures.md "Breadcrumbs") for plain segments; text field with suggestions: `ui.input` + `ui.autocomplete`/`combobox` (docs/ui/text-input.md "Autocomplete", "Search fields"); popup via `ui.popover` (docs/ui/overlays.md). GAP: width-budgeted breadcrumb with overflow menu and in-place edit swap (build custom); pill-shaped omnibar styling is plain styling (docs/ui/styling.md).

## 3. CommandBar (h 36; hidden for virtual views)

Normal mode (left to right):
- New menu (`new-menu-trigger`): New folder (Ctrl+Shift+N), New text file; hidden in tag:// and linux:// views.
- Clipboard group: Cut (Ctrl+X), Copy (Ctrl+C), Paste (Ctrl+V; enabled only if clipboard non-empty and not in tag/linux/archive), Rename (F2; tooltip says batch rename when >= 2 selected), Add to Shelf (`commandbar-add-shelf-btn`), Move to Recycle Bin (Del, destructive tone), Tag menu when `fileTagsEnabled` (6 colors with dot, check if all selected have it, "Clear tags").
- History group: Undo / Redo (Ctrl+Z / Ctrl+Y) with action label in tooltip (from UNDO stack).
- Sort menu (`sort-menu-trigger`): Name / Date modified / Type / Size; Ascending / Descending; Group by submenu (None, Name, Date modified, Type, Size); Calculate folder sizes (not in archive).
- View menu (`view-menu-trigger`): Extra large / Large / Medium / Small icons; Details; Columns (not in archive); Compact view; Show submenu (File name extensions, Hidden items (not in archive), Details pane).
- Contextual "Extract all" button (`commandbar-extract-all-btn`) when exactly one supported archive file is selected.
- Right: Analyze space (chart-pie, if `diskTreeEnabled`), Pin/Unpin current folder in Favorites.
Archive mode replaces the clipboard group: Exit archive (`archive-exit-btn`, arrow-up to host folder), Extract selected (`archive-extract-selected-btn`), Extract all (`archive-extract-all-btn`), Open in app for 3mf (`archive-open-external-btn`).
- Store: TABS (view mode, sort, groupBy, per-folder layout via PREFS `explorer.folderLayouts.v1`), CLIP, UNDO, TAGS, SIZES, PREFS.
- myzig: `ui.toolbar` (structures.md "Toolbars"), `ui.menu` with submenus/checks (docs/ui/menus.md "Menus of a button"), tooltips with shortcut text (overlays.md "Tooltips"), `ui.shortcut` labels (navigation.md "Key combinations"). GAP: tooltips that show `Mod` shortcut hints automatically; colored dot menu items (use custom item content).

## 4. Sidebar

`bg-sidebar` column, scrollable; sections in order:
1. Home pill (h 32, `home`).
2. Quick-access grid (`sidebar-quick-grid`): 3 per row, icon 18 + label; tones: desktop primary, downloads success, documents code, pictures archive, music media, videos destructive. Items are draggable (> 8 px) to reorder or move to Favorites; drop-to-pin empty hint `sidebar.dropPinIcon`; context menu Open / Open in new tab / Move to Favorites. External files dropped on an item import (copy/move) into it. Keyboard zone `sidebar-grid`.
3. Separator, then Favorites/Tags section with collapsible header and tab switch (tabs shown only when `fileTagsEnabled`; hovering a tab button while dragging switches after 320 ms). Favorites list: click navigates; context menu Open, Open in new tab, Move to icon grid, Unpin; drop target (priority 15) pins a dropped folder. Tags list: 6 colors with dot, localized name, count (`tagCounts`); click navigates `tag://<color>`; drop target (kind tag, priority 22) tags dropped paths (internal and external).
4. Cloud section (`sidebar-cloud-section`): detected cloud drives; provider tone; tooltip path; context menu Open, Open in new tab, Open in new window, Analyze space (if diskTree), Pin/Unpin. Hidden when empty.
5. "This PC" tree (`sidebar-this-pc`): home folder + drives as roots; lazy children via `FileSystem.listDir(showHidden)` up to depth 8; chevrons; drive rows show free bytes, ProgressBar usage (destructive when >= 90%), tooltip `home.freeOf`; context menu Open, Open in new tab, Analyze space, Expand/Collapse; external drops onto folder rows import files. Keyboard zone `sidebar-tree` (see ui-keymaps).
6. WSL section (`sidebar-wsl-section`, collapsed by default): root "Linux" -> `linux://`; distro rows (default/version in tooltip); lazy folders; context menu Open, Open in new tab, Open in new window, Open in terminal, Expand/Collapse, Pin/Unpin. Hidden when no distros.
7. Recycle Bin row (context menu Open / Open in new tab).
8. Footer (h 32): Settings button; update pill: available (`cloud-download` "Update" -> `downloadAvailableUpdate` or open download page), downloading (`loader-circle` spinning + percent -> opens Settings About), ready (`arrow-up` "Restart", primary pill -> `applyUpdateNow`); `sidebar-update-btn`.
- Store: PREFS (favorites, quick access items, sidebarOpen/Width, tags enabled), TABS (navigate/open in tab), TAGS, UPD, global drives/cloud/WSL signals, DRAG coordinator.
- myzig: `ui.sidebar` (`src/ui/sidebar.zig`, structures.md "Sidebars"), `ui.outline`/tree (lists.md "Trees", "Outlines"), `ui.progress`, collapsible (`src/ui/collapsible.zig`). GAP: draggable reorder between grid and list (use ui.dragdrop lists.md "Dragging items"), hover-to-switch tab while dragging, mixed grid + list sidebar; lazy async tree children.

## 5. FileListView (one per pane)

Common:
- Header chrome: for dual pane a DualPaneHeader (h 36; active pane has top border primary and accent/55 bg): back, up, home buttons; path breadcrumb (last 2 segments, "..." for parent), click to edit (Enter commits, Esc cancels); view toggle list/grid; sync-to-other-pane arrow; swap panes (`arrow-left-right`); detach right pane to tab (`external-link`); close second pane (x); header drag > 8 px starts pane drag (detach to tab bar / swap).
- States: loading (`fileList.loadingFolder`, slow-switch indicator after 180 ms); error EmptyState (alert-circle, `fileList.couldNotOpenFolder`, Retry / Go Home; encrypted archive: lock icon + "Enter password" -> `unlockArchiveAndRefresh`); empty folder (folder icon + New folder button); search no match (`fileList.noMatchingItems` + Clear filter); tag empty; archive empty; WSL empty (`sidebar.wslEmpty`).
- Banners: global-search banner (`global-search-banner`: `fileList.searchingAllDisks` / `globalSearchSummary` with query, count, ms; buttons Folder scope, Clear filter); ArchiveHeaderBanner (archive name, exit, extract actions).
- Home path (`home://`, not global search) renders HomeView instead (section 15).
- Pane: click on blank clears selection (suppressed 150 ms after a marquee); pane is a drop target (priority 10) for internal drags and OS file drops (`importDroppedFiles`), ring-2 primary/60 when hovered; focus follows `focusPaneSeq`; scroll selection into view; cancels folder-size/git jobs on path change; auto folder sizes if pref; git status request on path/pref/seq change.
- Views: details, grid (4 sizes), columns (single pane only; dual pane falls back to details). Compact flag shrinks rows.
- Selection visuals: selected = accent bg; multi-selected focus cursor = primary border; cut items opacity 45%; dragged opacity 45%; drop-hover = primary border + primary/15.
- Entry interactions: click selects; Ctrl/Meta click toggles; Shift click range (additive with Ctrl); double-click (clickCount >= 2 or same item within 420 ms) opens; right-click shows context menu; drag start threshold 6 px (Ctrl = copy mode; Esc cancels); folder rows (not archives) are drop targets (priority 30); inline rename replaces the name cell; marquee selection (section 5.4).
- Store: TABS (listing, selection, view, sort, group, search), CLIP, XFER, SIZES, GIT, TAGS, DRAG, PREFS, UNDO.
- Backend: `FileSystem.listDir/statEntries/watch`, `Git.status`, thumbnails (file URLs), shell icons.

### 5.1 Details view (FileDetailsList)
Virtualized rows h 28 (compact 24), file icon 15/14, name (TruncatedText with tooltip only when truncated; extension hidden unless `showFileExtensions`), TagDots (8 px dots), columns: Name, Modified (`YYYY-MM-DD HH:mm`), Kind, Size (folders: cached size, "..." while calculating, "-" unknown; files via `formatBytes`). Kind hidden in dual pane or global search; global search adds Location (>= 140) and Actions (58) columns (buttons: `folder-open` open file location -> navigate + select; `eye` quick look). Name column shrinks to fit (min 120; global: <= 28% of usable, min 160). Column header (h 28): click sorts (chevron-up/down on active); resize handle (9 px hit area): live drag, persist on release, double-click (< 380 ms, no move) resets default; widths bounded by PREFS bounds. Group headers (GroupSectionHeader): chevron, label (primary, semibold), count, rule line; click toggles; context menu expand/collapse + collapse all/expand all; state kept per `normalizedDir::groupBy::groupId`, cleared on search; revealed selection auto-expands its group. Row gutter click clears selection.
- myzig: `ui.table` (docs/ui/lists.md "Tables"; `src/ui/table.zig`, `retained_table*.zig`) supports column widths, row choice, sideways scroll, frozen columns, reveal row; data-table.md for composition; `ui.measuredList` (`src/ui/measured_list.zig`) for variable row heights (group headers + rows). GAP: header resize with persist + double-click reset (verify `table_columns.zig`), grouped virtual list of 25k+ entries with group header rows (use measured_list + binary search as in `listSources.ts`).

### 5.2 Grid view (FileGridList)
Cells: xl width 192/icon 104/thumb h 160/row 244 (compact 232); lg 148/72/112/196 (184); md 116/48/80/164 (152); sm 92/32/48/124 (112). Columns = floor((viewportW - 24)/cellWidth) clamped 2..14. Padding p-3 gap-2 (compact p-2 gap-1.5). Cell: thumbnail for previewable images (object-contain, bottom aligned; failure cache falls back to icon), else FileEntryIcon; Git badge overlay; TagDots + name, centered, up to 4 lines, min-h 32. Grouping rows interleave group headers.
- myzig: `ui.gridview` (`src/ui/gridview.zig`, lists.md "Grid views"). GAP: variable-height rows with group headers in a grid (use measured_list of "row of cells"), thumbnail cache + async decode (`ui.images`, `src/ui/images.zig`).

### 5.3 Columns (Miller) view (FileColumnsView, `columns-view`)
Ancestor columns (one per path segment) each a list of entries; selecting a folder shows next column, scrolls horizontally to the right; Right opens a dir, Left = go up (single pane). Selecting a file shows nothing extra (details pane shows preview).
- myzig: horizontal `ui.scroll` of `ui.list` columns. GAP: Miller-column widget.

### 5.4 Marquee selection
Starts on blank area press + move > 5 px; ignores right-edge 14 px when scrollbar is present; auto-scroll within 30 px of edges every 16 ms; modes: replace, Shift = add, Ctrl = toggle (symmetric difference vs snapshot); hit-testing against rows / grid cells in content coordinates. Not started when an entry press is in progress or inline rename is active.
- GAP: no marquee in myzig (grep found none); build with `ui.gesture` (`src/ui/gesture.zig`, docs/ui/gestures.md) + overlay rect.

### 5.5 Context menus (FileListContextMenus, ShellContextMenu)
- Background menu: View/Sort submenus, New folder, New text file, Paste here, Refresh, Open in terminal, Properties, plus Windows shell "More options" extensions.
- Entry menu (file): quick-action bar (Cut, Copy, Rename, Delete icons), Open, Open with / Open externally, Run as administrator, Set as desktop wallpaper (images), Quick Look, Open file location (global search), Copy path, Add to Shelf, Tags (colors, clear), Compress to ZIP / Compress as..., Extract here / Extract to folder / Extract to custom... / Extract to other pane / Browse archive (new tab), Browse 3MF, Copy/Move to other pane (dual), Batch rename (>= 2), Properties, Move to Recycle Bin, "More options" (native shell menu, loaded lazily: `shellMenu.loadingExtensions`, `noExtensions`, `loadError`, `showNativeMenu`; pinned verbs configured in Settings > Files).
- Entry menu (folder): Open, Open in new tab, Open in new window, Analyze folder space, Copy folder path, etc.
- Archive entries use ArchiveEntryContextMenuItems (Open/Quick Look, Extract here/to..., Copy path); no mutation commands.
- Backend: `OsShell.shellMenu(paths, context)` and invoke verb, pinned verbs, open-with list.
- myzig: `ui.menu` context menus (menus.md "Context menus"). GAP: native Windows IContextMenu hosting (os-shell Rust crate equivalent in Zig via COM), loaded asynchronously and merged into our menu.

## 6. DetailsPane (right, 220..380 wide)
Shows for selection: large preview (image `details-image-preview`, 3D model `details-3d-preview`, text first 8 KB, markdown/pdf thumbnails; binary: `detailsPane.binaryUnavailable`; loading `detailsPane.readingPreview`; 3D paused/loading/unavailable states), name, kind, dimensions (images), geometry (tris/verts), size, modified, path with copy, Open / Open in app / Quick Look buttons, tags; multiple selection: count, total size ("+N more" list); no selection: current folder summary (`detailsPane.contents` "N folders, M files", total size). Toggle animates (LayoutAnimation 240 ms).
- Store: TABS (selection), SIZES, PREFS.detailsOpen/Width.
- Backend: `FilePreview.*` (Rust file-preview crate: image info, text head, model parsing STL/OBJ/GLB/3MF), thumbnails.
- myzig: `ui.image` (`src/ui/image.zig`), `ui.markdown` (docs/ui/markdown.md), `web_view` (docs/ui/web-view.md) for PDF if desired, `ui.canvas`/shaders for 3D (docs/ui/shaders.md, drawing.md). GAP: 3D model viewer (orbit/pan/zoom, wireframe, grid, iso/front/top/right presets), PDF rasterizer, video/audio players (`docs/audio.md` exists for audio only).

## 7. StatusBar (h 28)
Left: item count (`statusBar.countSingle/countMany`, or `filteredCount` "X of Y items" when filtering), selected count + total size, cut/copied counts, transient notice with dismiss. Middle: Git pill (`statusbar-git-pill`: branch, ahead/behind, modified/untracked/conflicts counts or "clean"; click refreshes; hidden if pref off). Right: Shelf toggle (`statusbar-shelf-btn`, tooltip `shelf.toggleTooltip`, count badge), view buttons (Details/Grid/Columns, Dual pane, Toggle details pane).
- Store: TABS, CLIP, GIT, SHELF, PREFS.
- myzig: plain row of text + icon buttons (docs/ui/buttons.md, button-groups.md); badge via `ui` styling.

## 8. QuickLookModal (`quick-look-modal`)
Centered modal with header (file icon, name, kind/modified/size, "Open", close), prev/next item buttons (Left/Right), body by type:
- Text/code/markdown: line count, Wrap toggle, truncated notice (first 512 KB), syntax highlight; markdown rendered.
- Image (fit), PDF (page controls Prev/Next, "Page x of y", rendering state), table (CSV/XLSX: `tableSummary`, `tableTruncated`, Col N headers), video/audio (play/pause, seek +/-10 s, mute, volume, loop, position slider, codec error), 3D model (Iso/Front/Top/Right presets, zoom in/out, wireframe, grid, 3D View/Thumbnail toggle, tris/verts/objects stats, simplified note, hints "Drag: Orbit, Right-drag: Pan, Scroll"; WebGL-unavailable fallback), archive entries (extracted to temp then previewed), folders (listing summary).
- Encrypted archive: prompts password (`dialogs.encryptedArchiveTitle`).
- Space toggles, Esc closes, Left/Right steps selection while open.
- Store: TABS selection, per-window quick look state (ui-state.md section 3), PREFS.
- myzig: `ui.dialog` (`src/ui/dialog.zig`, overlays.md "Dialogs"), `ui.markdown`, `ui.codeEditor` read-only (docs/ui/code-editor.md), `ui.image`, `ui.table`, `ui.slider`. GAP: PDF, video, 3D viewer, spreadsheets parsing (XLSX), syntax highlighting languages coverage (check code-editor.md).

## 9. QuickLauncherModal (`quick-launcher-modal`) / floating popup window
Search input (`launcher-search-input`, placeholder `launcher.placeholder`), scope chips All / Apps / Files (Tab cycles), clear button, status chip (statusIdle/Indexing/Live/Mft/Service/ServiceIndexing/UserFolders), hits meta ("N hits - M ms"), install-service button (one-time UAC) with fallback hint, results list (icon, name, path; apps and files; reveal button; math results for `= expr`; `ext:stl` filters; `tag:red` filters; pinyin initials), footer hints (`launcher.footerHints`: Enter Open, Ctrl+Enter Reveal, Tab Scope, = Calc), "Building search index..." and "No results" states.
- Keys: Up/Down step, Enter open, Mod+Enter reveal, Tab scope, Esc close.
- Store: LAUNCH (query, scope, results, MRU, hotkey registration), PREFS (quickSearchEnabled, floatingLauncher, globalHotkey*).
- Backend: `QuickSearch.*` (Rust quick-search crate: NTFS MFT index, user-folder fallback, app index), `OsShell.launchApp/reveal`, service install/uninstall.
- myzig: `ui.commandPalette` (`src/ui/command_palette.zig`, docs/ui/command-palette.md) fits item list + options + shared actions; second borderless window via `app.newWindow` + global hotkey (`src/hotkeys.zig`). GAP: NTFS MFT index service, app discovery, math evaluator, pinyin matching, floating always-on-top popup positioning.

## 10. SettingsView (`settings://`, `settings-view`)
Header (h 48): gear icon + title, "Find a setting" pill search (`settings-search-input`, clear button). Left nav (w 208): general, appearance, files, shortcuts, launcher ("Search & Launcher"), disktree, git, about (`settings-nav-<id>`, icons settings, contrast, folder, keyboard, zap, chart-pie, git-branch, info). Right canvas: max width 740, p 32/24; shows only the active section's cards, or, when the search query is non-empty, all cards whose keyword list matches (section heading `settings.searchResults`, `showingMatching`, empty state `noMatchingTitle/Desc`). `requestSettingsSection(id)` (from update pill, release notes, etc.) jumps to a section.

Cards (control types: switch, segmented option row, stepper, dropdown, buttons) and their stores (PREFS unless noted):
- General: restoreTabsOnStartup (switch); launchAtLogin (OS login item; unavailable text in dev); minimizeToTray (keep running after close); defaultFolderHandler (OsShell.setDefaultFolderHandler); winEHandler (Win+E / File Explorer icon); singleWindowMode; defaultOpenLocation (Home / Desktop / Downloads / Documents / User folder); shell integration status note.
- Appearance: language (System / English / Simplified Chinese); theme (System / Light / Dark / Dark Gray); accent (6 swatches); window material (Mica / Mica Alt / Solid); typography (font family: Bundled Noto Sans SC / System default / installed font picker with filter + refresh; font size stepper 12..18 with presets 12,13,14,15,16,18 and Reset; live preview); file icons (Windows System / Lucide).
- Files: show hidden items; colored file tags enable; auto-calculate folder sizes; Windows Quick Access sync (Sync now, status text); pinned context-menu items (drag-reorderable list with unpin, Clear all, submenu badge).
- Shortcuts: static reference list (shortcuts.* keys, rendered as key chips + description).
- Launcher: enable quick search & launcher (+ service status, Install/Uninstall service, summary line), floating launcher window, global wake hotkey enable + combo choices (conflict message `launcher.hotkeyInUse`), related tray/login cards.
- DiskTree: enable; default metric (Size / Files); default sort (Largest / Most files / Oldest / Newest); include hidden; apparent size; treemap depth (stepper); scan workers (Miser / Balanced / Aggressive / Drain My Battery, with CPU count from `DiskTree.cpuCount()`).
- Git: enable badges; Git CLI status (detected version/path, Detect, custom path input + Apply/Auto); show clean badge; show ignored badge; show branch in status bar; badge legend; live watch; scan child repos; local drives only; query timeout (secs options); max child repos; worker threads; Clear cache.
- About: tagline, version/app id/platform/CPU/search engine/architecture rows, Copy version info, Open logs folder, GitHub link; software updates card (Check for updates, state text for checking/downloading with version and percent/cancelling/available/ready/queued on quit/error/dev notice; Download update / Open download page / Install & restart / Install on quit; auto-download toggle); "What's new" opens ReleaseNotesModal.
- Store: PREFS, UPD, LAUNCH, GIT, WIN, TAGS.
- Backend: `OsShell.setDefaultFolderHandler/setWinEHandler/shellIntegrationStatus/setLaunchAtLogin/openExternal`, `Clipboard.writeText`, system fonts enumeration, `DiskTree.cpuCount`, Git CLI detect, QuickSearch service install.
- myzig: `ui.form` controls (docs/ui/forms.md, choices.md, button-groups.md, ranges.md), `ui.combobox` for fonts with filter, `ui.tabs`/`sidebar` for nav, `ui.switch`, text input. GAP: system-font enumeration, OS shell integration (registry), login item (grep found none), keyword-based settings search (build: static keyword table per card).

## 11. ShelfPanel (`shelf-panel`)
Bottom dock toggled by Alt+Shift+S/status bar: title with count, hide (`shelf-close-btn`), Clear (`shelf-clear-btn`), item chips (icon, name, remove x; `shelf-item-<name>`), "Move here" (`shelf-move-here-btn`) and "Copy here" (`shelf-copy-here-btn`) into the active folder (auto-clear after move), empty hint (`shelf-empty-hint`), drag hints (`shelf-drag-drop-hint`, `shelf-inline-drop-hint`: "Drop here to add to Shelf"). Items can be dragged out to panes/folders; dropping files from panes or OS adds items. Animated height 200 ms.
- Store: SHELF, XFER (move/copy), DRAG.
- myzig: `ui.drawer` (`src/ui/drawer.zig`, docs/ui/drawer.md) or plain panel; horizontal scroll of chips; drop target via `ui.dragdrop`.

## 12. DiskTreeView (`disk-tree-view`, `disktree://<root>`)
Controls bar: up-to-parent, rescan, open folder, close tab, sort menu (Largest/Most files/Oldest/Newest), metric toggle (Size/Files), hidden files toggle, apparent size toggle, depth stepper, scan workers menu (+ CPU badge), summary (`size - files - folders`), scan progress with Cancel, failed state with Retry. Left list panel (resizable, `diskTree.resizeList`): tabs Items / Largest files, filter input (`disk-tree-filter-input`, name or .ext), rows with name, size, percent bar, age color; right Treemap panel: squarified rectangles colored by category (folder/media/code/archive/document/app/other) or age buckets (recent <7d, <30d, <6m, <1y, 1-3y, >3y), click drills into folder, hover tooltip (`clickToOpen`), up-to-parent, legend. Context menu on items: Drill into folder, Open folder in app, Reveal in app, Open in Terminal (Ctrl+`), Move to Recycle Bin (toast `trashedOk/Fail`).
- Store: PREFS.diskTree*, TABS (disktree tab), XFER (trash), toasts.
- Backend: `DiskTree.scan(root, opts)`, progress events, cancel, `DiskTree.cpuCount`.
- myzig: `ui.chart` (docs/ui/chart.md) has line/area/bar/scatter/pie only. GAP: treemap chart (build via canvas + drawing.md; squarified layout in Zig), scanner (Zig implementation of disk-tree crate).

## 13. TrashView (`trash://`, `trash-view`)
Toolbar: filter input (`trash-filter-input`), sort (Name / Original path / Deleted / Size), Select all / Deselect all, Restore (`trash-restore-btn`, "Restore (n)"), Delete permanently (`trash-delete-btn`, confirm), Empty (`trash-empty-btn`, confirm dialog with count). List (`trash-list`): name, original location, date deleted, size; click / Ctrl / Shift select; context menu Restore, Copy original path, Delete permanently; empty and no-match states; loading state; toasts for restored/deleted counts.
- Store: TABS (trash tab), toasts.
- Backend: `OsShell.listTrash/restoreTrash/deleteTrash/emptyTrash` (Windows Recycle Bin via shell API; on Linux, freedesktop trash spec).
- myzig: `ui.table` with multi-select (multi_select.zig), `ui.alertDialog` (overlays.md). GAP: Recycle Bin enumeration backend.

## 14. ExplorerDialogs
- New folder / New file: name input (`dialog-name-input`), validation `dialogs.enterName`, default "New folder".
- Compress: archive name, format (zip, 7z, tar.gz..., `ARCHIVE_FORMATS`), optional password (`dialog-compress-password-input`).
- Extract: destination input (`dialog-extract-dest-input`) + Browse (`dialog-extract-browse-btn`, folder picker), "Show extracted files when complete" switch (`dialog-extract-show-switch`), validation `enterDestPath`.
- Archive password / unlock: password input (`dialog-password-input`), wrong-password error.
- Submit button `dialog-submit`; Enter submits, Esc cancels.
- myzig: `ui.dialog` + `ui.input` + `ui.select`/choices (overlays.md, forms.md). Folder picker: `myzig` dialog module (`src/dialog.zig`, native pick-folder).

## 15. HomeView (`home://`)
Sections: Favorites (cards; context Open / Open in new tab / Unpin; tooltip `home.openFavorite`), Drives (cards with name, free of total, usage bar destructive >= 90%, Analyze space button when diskTree enabled), Recent locations (`home.recentLocations`; empty `home.noRecentFolders`), also quick access. Click opens in current tab.
- Store: PREFS (favorites, recents), global drives.
- myzig: `ui.grid`/flex wrap cards (docs/ui/grid.md), `ui.progress`.

## 16. BatchRenameDialog (`batch-rename-dialog`)
Mode tabs: replace, affix, number, case. Options (BatchRenameOptions): find, replace (`batch-find-input`, `batch-replace-input`), caseSensitive, includeExtension, prefix/suffix (`batch-prefix-input`, `batch-suffix-input`), baseName (`batch-base-input`), startNumber (`batch-start-input`), padDigits (1..4), numberPosition prefix/suffix, separator options (default "_"), caseTransform (keep, lower, upper, title, kebab, snake), newExtension (`batch-ext-input`). Live preview table (original -> new, status unchanged/ready/conflict/invalid with reason), counts changed/errors. Submit (`batch-rename-submit`) disabled on errors; Cancel (`batch-rename-cancel`). Logic in `src/batchRename.ts` (port as pure Zig with tests).
- Undo: one history entry, two-phase rename (ui-state.md section 4).

## 17. PropertiesDialog (`properties-dialog`)
Fields: icon, name, type, location (copy path button), size (+ bytes), contains (folders/files, async stats `calculatingStats`), created, modified, hidden, read-only, SHA-256 (`properties-sha256`: Calculate button, progress, Copy hash), Open system properties button. Alt+Enter opens.
- Backend: `FileSystem.stat`, hashing, `OsShell.showProperties`.

## 18. TransferConflictDialog (`transfer-conflict-dialog`)
Title `conflict.title`, badge Copy/Move/Extract, "Conflict n of m", incoming vs existing cards (name, size/modified, folder meta), "In folder", buttons Overwrite (`conflict-overwrite`), Skip (`conflict-skip`), Keep both (`conflict-keep-both`), Cancel (`conflict-cancel`), "Apply to all" checkbox.

## 19. TransferProgressBanner / ServiceUpdateBanner
- Transfer banner: label by kind (copying to, moving to, trashing, deleting, compressing, extracting), item count, progress bar with bytes, Pause/Resume, Cancel (shows "Cancelling..."); taskbar progress mirror. Multiple concurrent transfers queue per window.
- ServiceUpdateBanner (`service-update-banner`): hint that the background search service has an update, actions Update now (`service-update-banner-action`), Later (`service-update-banner-dismiss`).
- myzig: `ui.progress`, `ui.alert` inline (docs/ui/feedback.md "Inline alerts"); taskbar progress via `window_types.zig` (taskbar module).

## 20. ReleaseNotesModal
Shows "What's new" from `src/releaseNotes.ts` data (localized en/zh bodies aligned with CHANGELOG), automatically once after upgrading from previous version (stored last-seen version), buttons Close (`release-notes-close-btn`) and GitHub (`release-notes-github-btn`).
- myzig: `ui.dialog` + `ui.markdown`.

## 21. ToastStack (`toast-stack`)
Bottom-right stack of toasts, tone (info/success/warning/error), message, copy button for errors (`toast-copy-<id>`, `toast.copied`), dismiss (`toast-dismiss-<id>`); auto-dismiss by tone; per-window.
- myzig: `src/ui/toast.zig`, toast_view.zig (overlays.md "Toasts") - no gap beyond copy-to-clipboard button.

## 22. FileDragGhost (`file-drag-ghost`, `pane-drag-ghost`, `tab-drag-ghost`)
Follows pointer: file icon stack with count badge, and action label by hovered target: `dragGhost.moveTo/copyTo/extractTo/openInNewTab/pinToFavorites/addTag/dropOnTag/addToShelf` (Ctrl switches move/copy). Tab drag ghost and pane drag ghost are title chips. When the pointer leaves the window with files it hands over to OS drag (`startExternalFileDrag`).
- myzig: `ui.dragdrop` preview (drag-and-drop.md "The preview"), external via `myzig.systemDrag(win)` (Windows OLE) and `transfer.fileData`. Drop-in from OS: `on_drop` / `file_drop` (docs/ui/file-drop.md). Gap: drag from within window to other app on Linux (systemDrag returns null).

## 23. AppErrorBoundary
Catches render errors per scope (workspace, quick-look, launcher): card with alert icon, title, message, "Copy error", "Go home" (workspace), "Try again"; logs via `logError`. Zig has no exceptions: implement as an error-state slot per scope set when an action returns an error, plus panic hook logging.

## 24. InlineRenameInput (`inline-rename-input`)
Replaces the name cell (details: single line; grid: multi-line centered). Pre-selects the base name without extension; Enter commits (validates empty/invalid chars/duplicates, toast on error), Esc cancels, blur commits; click outside commits. Rename pushes UNDO.
- myzig: `ui.input` with selection range API (docs/ui/text-input.md "The buffer").

## 25. FileEntryIcon / GitStatusBadge / TagDots
- FileEntryIcon: size parameter; mode lucide (name via `fileIconForEntry`, tone by kind: folder, code, media, archive) or system (OS shell icon per extension/path, cached and prewarmed, thumbnails for previewable images in grid).
- GitStatusBadge overlay (bottom-left of icon): clean (green check, optional), modified, added, untracked, conflict, ignored (muted); aggregate on folders; tooltip.
- TagDots: up to 6 colored 8 px dots next to the name.
- myzig: `src/ui/icons.zig`/`lucide` (docs/ui/rendering.md), `ui.image`. GAP: Windows shell icon extraction (SHGetFileInfo/IShellItemImageFactory) -> RGBA -> atlas texture.

## 26. Menus / tooltips / popups used app-wide
All menus: popup surface min-w 176, rounded, border, bg-popover, padding 4, shadow-lg, enter animation 100 ms (opacity 0 + scale .95 + translate-y -4 -> 1). Items: label, optional icon, shortcut text (right aligned), checked state, submenu, disabled, destructive. Tooltips: delay on hover, shortcut text; TruncatedText shows tooltip only if truncated.
- myzig: `ui.menu`, `ui.contextMenu`, `ui.tooltip` (menus.md, overlays.md).

## 27. System integration (non-UI but UI-visible)
Tray icon + menu (Open VeloFiles, New Window, Quick Launcher, Check for Updates / update states, Settings, Quit; tooltip reflects update state), global hotkey (default Alt+Space), single instance + second-instance args (CLI `/select`, folder path), launch at login, taskbar progress, window backdrop, native file dialogs, clipboard file lists (CF_HDROP with cut/copy effect), file association registration, auto-update (GitHub Releases). myzig: `myzig.Tray` (`src/myzig.zig`), `src/hotkeys.zig`, `myzig.clipboard`, `docs/updates.md`, `docs/windows.md`.

## 28. Multi-window
`Ctrl+N`, tab "Move to new window", detach drag; per-window TabsStore; global stores synced via IPC events (prefs, tags, shelf, folder sizes). `singleWindowMode` pref routes external opens to the focused window. See ui-state.md section 13. myzig: `app.newWindow` (`src/app.zig`) + `src/ipc.zig`/`channel.zig`.

## 29. Per-component test ids
Preserve the `testID` names listed per section when porting tests (`ui.Tester` finds by label/id; see ui-tests.md).

## 30. myzig gaps (build ourselves)
1. Marquee (rubber-band) selection for list and grid.
2. Draggable/reorderable/pinnable tab strip with overflow scroll, tab detach/merge, pane header drag, and drop-zone overlays (custom on ui.dragdrop).
3. Measured virtual list with group headers and grid rows (compose from measured_list + gridview); 25k+ entries source with binary search.
4. Table column resize persistence + double-click reset (verify).
5. Miller columns widget.
6. Width-budgeted breadcrumb with overflow menu and edit swap; path autocomplete popup (compose).
7. Split panes with max width and persisted size (only `.min` documented).
8. Treemap chart + disk scanner.
9. 3D model viewer (STL/OBJ/GLB/3MF), PDF viewer, video player, XLSX/CSV preview.
10. Native shell context-menu hosting, open-with list, properties dialog, Recycle Bin enumeration/restore, shell icons and thumbnails, wallpaper setting.
11. Drag-out to other apps on non-Windows (`systemDrag` null), drop-in works via on_drop.
12. Quick launcher backend (NTFS MFT index, app discovery, math evaluator, pinyin matching), global hotkey (verify Windows), floating launcher window.
13. Updater (GitHub Releases download, install on quit/restart, tray reflecting state), launch-at-login, default-folder-handler registration, single-instance with args.
14. System fonts enumeration and font-picker; runtime font-family and font-size switching.
15. i18n: conversion of the locale files (see ui-i18n.md).
16. Git status scanner (replace Rust git crate), directory watcher integration (`src/file_watch.zig` exists; verify Windows ReadDirectoryChangesW).
17. Window backdrop (Mica/MicaAlt) and custom title bar on Windows (verify `window_types.zig` options).
