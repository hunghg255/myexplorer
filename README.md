<div align="center">

<img src="assets/icon.png" alt="MyExplorer icon" width="84" />

# MyExplorer

**A fast, native Windows file explorer written in Zig on [myzig](https://github.com/hunghg255/myzig).**

Tabbed workspace · Dual pane & File Shelf · Git status overlays · Cloud & WSL · Quick Look · Virtual archives · DiskTree · Zero-UAC NTFS search

[![CI](https://github.com/hunghg255/myexplorer/actions/workflows/ci.yml/badge.svg)](https://github.com/hunghg255/myexplorer/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/hunghg255/myexplorer?display_name=tag)](https://github.com/hunghg255/myexplorer/releases)
[![Platform](https://img.shields.io/badge/platform-Windows%2010%20%2F%2011%20(x64)-0078D6)](#download--installation)
[![Built with](https://img.shields.io/badge/built%20with-Zig%200.17%20%2B%20myzig-F7A41D)](#development)
[![License: MIT](https://img.shields.io/badge/license-MIT-22C55E)](LICENSE)

[Download](#download--installation) · [Features](#features) · [Shortcuts](#keyboard-shortcuts) · [Development](#development) · [Changelog](CHANGELOG.md)

</div>

---

MyExplorer is a full rewrite of [VeloFiles](https://github.com/shixiaozhong/VeloFiles) (NSH + TSX + Rust) in Zig 0.17.0. The UI is drawn natively on the GPU (Direct3D 11): no webview, no JavaScript, no C dependencies, one small executable. Feature parity with VeloFiles 0.4.1 is the goal; [docs/port/](docs/port/) is the porting spec, and the changelog says what each release contains.

## Features

### Tabbed workspace, dual pane & File Shelf
- **Tabs and multi-window**: pin and duplicate tabs, detach a tab into a new window, session restore, reopen closed tabs (`Ctrl+Shift+T`), Home overview, independent windows (`Ctrl+N`).
- **Views with per-folder memory**: Details, Grid (several icon sizes), Miller Columns, Compact; `Group by` Name / Date modified / Type / Size, with sort, grouping and icon size remembered per folder.
- **Dual pane (`Alt+Shift+P`) and File Shelf (`Alt+Shift+S`)**: split a tab side by side, switch the active pane with `Tab`, and stage files across folders on the shelf for batch copy, move or compress.
- **Address bar and live refresh**: path autocomplete with `Tab` completion (`Ctrl+L`), directory watching with auto-refresh, folder sizes on demand with caching.

### Git status overlays, cloud drives & WSL
- **Git status**: file and folder badges, ancestor status bubbling, branch and ahead/behind pill in the status bar, `.gitignore` filtering, live repository watching.
- **Cloud drives and WSL**: sidebar entries for OneDrive, iCloud, Dropbox, Google Drive and other sync roots, and registry-based WSL distribution browsing (`\\wsl.localhost\...`) that does not wake stopped VMs.

### Quick Look (`Space`)
- Step through files with `Left` / `Right`: syntax-highlighted code and text, Markdown, CSV/TSV tables, images, audio and video, Windows PDF rendering, and 3D models (`.stl`, `.obj`, `.glb`, `.gltf`) with orbit, pan and zoom.
- **File Properties (`Alt+Enter`)** with an on-demand SHA-256 checksum.

### Virtual archive browsing
- Browse `.zip`, `.7z`, `.3mf` and `.tar` family archives (`.tar.gz`, `.tar.bz2`, `.tar.xz`, ...) as read-only folders, preview inner files, extract selectively, and compress or extract in the background with progress and cancellation. All archive codecs are pure Zig.

### Disk space analyzer (DiskTree)
- Opt-in in Settings: a multi-threaded scanner and an interactive squarified treemap with category filters, size/file-count metrics and largest/oldest/newest views.

### Quick Launcher & zero-UAC full-disk search
- **Quick Launcher (`Alt+Space`) and global search (`Ctrl+K`)**: Start Menu apps, shortcuts and full-disk files with MRU ranking, pinyin matching, filter prefixes (`ext:`, `tag:`, ...) and an inline calculator (`= (128 + 32) * 2`).
- **Optional index service (`MyExplorerIndexService.exe`)**: a one-time UAC install runs a Windows service that indexes NTFS through the MFT and USN Journal over a local-only named pipe, so instant full-disk search needs no Administrator rights.

### File operations & Windows integration
- Concurrent transfers with pause, resume and cancel, conflict resolution (overwrite, skip, keep both, apply to all), Undo/Redo, Recycle Bin and permanent delete.
- Drag and drop between folders, tabs, panes, the shelf and the sidebar; two-phase Batch Rename (`F2` on 2+ items) with collision preview.
- Recycle Bin view, colored file tags, native shell icons and `Open with...`, Windows Terminal and VS Code actions, tray icon and global wake hotkey, English and Simplified Chinese, themes and accent colors, and in-app updates (Settings -> About).

---

## Download & Installation

Download the latest release for **Windows 10 / 11 (x64)** from [GitHub Releases](https://github.com/hunghg255/myexplorer/releases):

| Package | File pattern | Best for |
| :--- | :--- | :--- |
| **Windows Installer** | `MyExplorer-v*-windows-x64-setup.exe` | Standard per-user installation (no admin rights) with Start Menu shortcut and uninstaller |
| **Portable ZIP** | `MyExplorer-*-windows-x86_64.zip` | Unzip and run anywhere |
| **Update manifest** | `update-windows-x86_64.json` (also `latest.json`) and `myexplorer-*-windows-x86_64.exe` | Signed files the built-in updater downloads automatically; you do not need them |
| **Checksums** | `SHA256SUMS.txt` | Verifying download integrity |

Verify file integrity in PowerShell and compare with `SHA256SUMS.txt`:

```powershell
Get-FileHash .\MyExplorer-v0.5.0-windows-x64-setup.exe -Algorithm SHA256
```

> **Note on `MyExplorerIndexService.exe` (optional):** both the installer and the portable ZIP put `MyExplorerIndexService.exe` next to `MyExplorer.exe`. The service is **not** installed or started automatically. If you want instant full-disk NTFS search without running MyExplorer as Administrator, open **Settings (`Ctrl+,`) -> Tools**, enable Quick Search and click **Install Service** once. It talks to the app only over a local named pipe, with no network access.

---

## Keyboard Shortcuts

`Ctrl` is the modifier; shortcuts that edit files do not fire while a text field has focus.

| Shortcut | Action |
| :--- | :--- |
| `Alt+Space` | Toggle Quick Launcher (also the global wake hotkey; needs Quick Search enabled) |
| `Ctrl+K` | Global (full-disk) search |
| `Ctrl+F` | Filter / search in the current folder |
| `Ctrl+L` | Edit the address bar path (`Tab` completes) |
| `Space` | Toggle Quick Look (`Left` / `Right` step between files) |
| `Alt+Enter` | File Properties |
| `Alt+Shift+P` | Toggle dual pane (`Tab` switches the active pane) |
| `Alt+Shift+S` | Toggle the File Shelf |
| `Ctrl+N` | New window |
| `Ctrl+T` / `Ctrl+W` / `Ctrl+Shift+T` | New tab / close tab / reopen closed tab |
| `Alt+Left` / `Alt+Right` / `Alt+Up` (`Backspace`) | Back / forward / parent folder |
| `F5` / `Ctrl+R` | Refresh |
| `Ctrl+Shift+N` | New folder |
| `F2` | Rename (1 item) or Batch Rename (2+ items) |
| `Ctrl+C` / `Ctrl+X` / `Ctrl+V` | Copy / cut / paste |
| `Ctrl+Shift+C` | Copy full paths |
| `Ctrl+A` | Select all |
| `Ctrl+Z` / `Ctrl+Y` (`Ctrl+Shift+Z`) | Undo / redo file operation |
| `Delete` / `Shift+Delete` | Move to Recycle Bin / delete permanently |
| `` Ctrl+` `` | Open the current folder in the terminal |
| `Ctrl+,` | Open Settings |
| `Esc` | Close the topmost dialog, preview or edit, then clear search and selection |

The full list, including file list navigation and mouse gestures, is in [docs/port/ui-keymaps.md](docs/port/ui-keymaps.md).

---

## Development

### Prerequisites
- **Zig 0.17.0**. Nothing else builds the app; it cross-compiles to Windows from any machine.
- `git clone --recursive` (myzig is a submodule in `third_party/myzig`; otherwise `git submodule update --init`).
- *(Release packaging only)* the myzig CLI (built from `third_party/myzig/cli`) and [NSIS](https://nsis.sourceforge.io) (`makensis`) for the installer.

### Build, run, test

```sh
zig build                                   # host build: zig-out/bin/myexplorer
zig build run                               # run it
zig build -Dtarget=x86_64-windows-gnu -Doptimize=ReleaseSmall   # the real target, from any machine
zig build test                              # unit tests and offscreen view tests
zig build test-service                      # index service tests
zig build lines                             # every .zig file is at most 600 lines

# render a screenshot headlessly, optionally after scripted input
zig-out/bin/myexplorer --myzig-snapshot=shot.png --myzig-script="click:Settings"
```

See [CLAUDE.md](CLAUDE.md) for the layout and coding rules and [docs/port/](docs/port/) for the spec.

### Release packaging

Releases are built by the [myzig CLI](third_party/myzig/docs/cli.md) from [myzig.zon](myzig.zon); `build_command` runs `tools/bundle-service.sh`, which builds `MyExplorerIndexService.exe` into `resources/` so it ships beside `MyExplorer.exe`.

```sh
(cd third_party/myzig/cli && zig build -Doptimize=ReleaseSafe --prefix ~/.local)   # once
export MYZIG_UPDATER_PRIVATE_KEY="$(cat myzig-update.key)"   # from `myzig keygen`; signs the in-app update
tools/package.sh release
# -> release/MyExplorer-v<ver>-windows-x64-setup.exe, MyExplorer-<ver>-windows-x86_64.zip,
#    myexplorer-<ver>-windows-x86_64.exe, update-windows-x86_64.json, latest.json, SHA256SUMS.txt
```

Pushing a tag `v<version>` (the version in `build.zig.zon`) runs [.github/workflows/release.yml](.github/workflows/release.yml), which does the same on Linux and publishes the GitHub Release. It needs the repository secret `MYZIG_UPDATER_PRIVATE_KEY`; the matching public key is `updates.public_key` in `myzig.zon`.

---

## Contributing & Docs

- Read [CHANGELOG.md](CHANGELOG.md) for release history (VeloFiles history is kept below the 0.5.0 entry) and [DESIGN.md](DESIGN.md) for design notes.
- Pull requests are welcome; please run `zig build test`, `zig build lines` and the Windows cross-build before submitting.

## License

MIT. Based on VeloFiles by shixiaozhong (MIT).
