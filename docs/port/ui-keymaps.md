# Keyboard shortcuts and mouse gestures

Source: `src/app/ExplorerKeymaps.tsx`, `src/components/sidebar/sidebarShared.tsx`, AddressBar, QuickLauncherModal, file-list interaction modules. `Mod` = Ctrl on Windows/Linux, Cmd on macOS (the reference treats `control` or `platform` modifiers alike for selection).

myzig mapping: `ui.shortcut` / key combinations (docs/ui/navigation.md "Key combinations", "Actions"), focus groups (navigation.md "The keyboard's focus", `src/ui/focusgroup.zig`) for the file list / sidebar zones, `ui.Tester` key input (docs/ui/testing.md). Contexts below map to conditions evaluated before dispatch.

## 1. Contexts

- `always`: fires even while a text field is focused.
- `notEditing`: fires only when no text input has focus and no inline rename is active.
- default (no tag): window-level, active unless a modal swallows it.
- `canNavigateFileList()` = no dialog, no inline rename, no conflict dialog, no path editing, no settings, no quick look, no properties, no launcher open; view is not virtual (unless global search); keyboard zone is `files`.
- Keyboard zones: `files`, `sidebar-favorites`/`sidebar-grid`, `sidebar-tree`, `search`, `path`. Pointer interaction or Tab-style focus requests set the zone.

## 2. Window-level shortcuts

| Keys | Action | Notes |
|---|---|---|
| Alt+Left / Alt+Right / Alt+Up | back / forward / up | active pane history |
| F5, Mod+R | refresh | folder + drives |
| Mod+N | new window | |
| Mod+T | new tab (default open location) | |
| Mod+Shift+T | reopen last closed tab | |
| Mod+W | close tab; if the window has 1 tab and more than 1 window exists, close window | pinned handled by close rules |
| Mod+K | global search: scope=global, focus + select search input | only if `quickSearchEnabled` |
| Alt+Space | toggle quick launcher | only if `quickSearchEnabled`; also the OS global hotkey (configurable) |
| Mod+Shift+N | new folder dialog | |
| Mod+, | open Settings tab | |
| Mod+` | open current folder in terminal | |
| Alt+Shift+P | toggle dual pane | |
| Alt+Shift+S | toggle shelf | |
| Mod+L (always) | edit path: start path edit, or focus + select-all the path input | |
| Mod+F (always) | focus the search input | |

## 3. Editing / clipboard shortcuts (notEditing)

| Keys | Action |
|---|---|
| F2 | rename (inline; batch rename dialog when >= 2 selected) |
| Mod+C | copy files |
| Mod+Shift+C | copy full paths (or current folder path when nothing selected) |
| Mod+X | cut |
| Mod+V | paste into current folder |
| Mod+Z | undo |
| Mod+Y, Mod+Shift+Z | redo |
| Mod+A | select all |
| Delete | move to Recycle Bin (no confirm) |
| Shift+Delete | permanent delete (confirm) |
| Alt+Enter | properties; blocked while dialog / conflict / settings / quick look / launcher open |
| Left / Right | previous / next item while Quick Look is open |
| Space | toggle Quick Look (see 5) |

## 4. Escape chain (first match wins)
close launcher -> cancel inline rename -> cancel file drag -> cancel tab drag -> cancel pane drag -> close quick look -> close properties -> cancel conflict dialog -> close dialog -> exit path editing -> clear search query -> clear selection.

## 5. File list navigation (`canNavigateFileList()`)

| Keys | Details / list | Grid | Columns (single pane) |
|---|---|---|---|
| Up / Down | move cursor +-1 row (auto-repeat) | +-gridColumnCount | +-1 |
| Left / Right | (no-op) | +-1 | Left = go up; Right = open if directory |
| Shift+Up/Down | extend range | extend range | extend |
| Shift+Left/Right | | extend range | |
| Home / End | first / last (Shift extends) | same | same |
| Backspace | go up | | |
| Tab | switch active pane (dual pane) | | |
| Enter | open primary selected entry (dir: navigate; file: open; archive: browse) | | |
| Space | Quick Look toggle: allowed when already open, or when the selected entry is a directory or non-browsable archive... (see ui-state.md quick look rules); not while dialog / inline rename / conflict / settings / launcher | | |

Cursor movement scrolls the entry into view and sets the selection (Ctrl-less move replaces selection).

## 6. Sidebar zones
- `sidebar-favorites` and quick grid: Up/Down (grid: +-3), Left/Right (grid: +-1), Home/End, Enter opens the focused shortcut.
- `sidebar-tree`: Up/Down, Home/End, Right (expand, or move to first child when expanded), Left (collapse, or go to parent), Enter navigates.

## 7. Address bar and search
- Path edit: Up/Down step suggestions; Tab completes (longest common prefix / selected suggestion); Enter commits; Escape cancels; Mod+L selects all.
- Pane header path edit (dual pane): Enter commits, Escape cancels.
- Search input: Down focuses results (selects first or moves down); Enter focuses results; Escape clears the query, else blurs and returns focus to files.
- Settings search: typing filters; clear button.
- Trash filter and DiskTree filter inputs: plain text filter, Escape clears (follow search input behavior).

## 8. Quick launcher
Up/Down step selection; Enter activate (open); Mod+Enter reveal in folder; Tab cycle scope (All, Apps, Files); Escape close; typing `=` expression calculates; `ext:xxx`, `tag:color` filters. Global OS hotkey default Alt+Space (user-selectable combos in Settings).

## 9. Dialogs
Enter submits, Escape cancels (new folder/file, compress, extract, password, batch rename, conflict, confirm dialogs, properties, release notes). Tab/Shift+Tab traverse fields. Dialog default buttons: conflict dialog has no default (explicit choice).

## 10. Tray menu
Shows accelerators Mod+N (New Window) and Alt+Space (Quick Launcher).

## 11. Mouse gestures

File entries (details/grid/columns):
- Click: select only; Ctrl/Meta-click: toggle; Shift-click: range (Ctrl+Shift adds the range to existing selection).
- Double-click (clickCount >= 2 or same item within 420 ms): open.
- Right-click: context menu (selects entry first if not selected).
- Press-move > 6 px on an entry: file drag (Ctrl held = copy instead of move; Esc cancels). Drop targets by priority: folder row/cell (30), tag row (22), favorites list (15), pane (10), tab, shelf, sidebar quick grid, tab bar (new tab), other window. Drag outside window: OS drag-out (copy/move per OS). Dwell: hovering a sidebar tab button while dragging switches tab after 320 ms; hovering a tab with a drag selects it after dwell.
- Press on blank area + move > 5 px: marquee (Ctrl toggles, Shift adds), auto-scroll at edges (30 px zone, 16 ms), 14 px scrollbar guard.
- Click on blank area of pane or row gutter: clear selection (suppressed 150 ms after a marquee).
- Click on a pane: makes it active (dual pane).
- Middle-click: (not specially handled; Ctrl+click on folder opens normally; use context menu "Open in new tab").

Tabs: click select; middle-click not bound in reference (close via x/Ctrl+W); drag > 8 px = reorder / split / detach; drop external folders from OS opens tabs; context menu on right-click.
Sidebar items: click navigate; right-click menu; drag > 8 px for quick grid and favorites reorder (cross-container move); drop files on folder rows imports; drag over Tags rows tags files.
Column header: click sort (toggles asc/desc); drag right-edge handle (9 px hit) resizes; double-click (< 380 ms, no movement) resets default width.
Group header: click toggles; right-click menu collapse/expand all.
Pane header (dual): click path to edit; drag > 8 px to detach/swap panes.
Resizable panels: drag handles for sidebar (196..340) and details pane (220..380); persisted widths.
Scroll buttons on the tab strip: click scrolls by max(192, 65% strip).
Treemap (DiskTree): click drills into folder, hover shows tooltip; right-click menu.
Quick Look 3D: left-drag orbit, right-drag pan, wheel zoom. Media: click play/pause, drag seek slider, drag volume.
Title bar: drag empty region moves window; double-click toggles maximize (OS).
Breadcrumbs: click segment navigates; click `...` opens hidden-ancestors menu; click empty area enters edit mode.
Status bar: click Git pill refreshes git; click shelf button toggles shelf; view buttons switch mode.
Update pill (sidebar footer): click triggers download / open Settings About / apply update.

## 12. Hold-modifier behaviors during drags
- Ctrl: copy instead of move (updates ghost label live).
- Shift (tab drag): immediate split semantics (per TopTabTitleBar drop logic).
- Escape: cancel any drag (file, tab, pane).
