# CLAUDE.md

myexplorer is a native file explorer for Windows 10/11, written in Zig 0.17.0
on [myzig](https://github.com/hunghg255/myzig) (native UI drawn on the GPU,
no webview, no JavaScript). It is a full rewrite of VeloFiles (NSH + TSX +
Rust). Feature parity with VeloFiles is the goal: the spec is `docs/port/`.

The VeloFiles sources are the reference, read-only, at
`/home/user/velofiles-ref` (or upstream `shixiaozhong/VeloFiles`). Port
behaviour, not code shape: idiomatic Zig, myzig widgets.

## Commands

```sh
git submodule update --init          # myzig, pinned, in third_party/myzig
zig build                            # zig-out/bin/myexplorer (host)
zig build -Dtarget=x86_64-windows-gnu   # the real target, from any machine
zig build test                       # unit + ui.Tester view tests, offscreen
zig build lines                      # every .zig file at most 600 lines
zig-out/bin/myexplorer --myzig-snapshot=shot.png --myzig-script="click:Settings"
```

Before reporting work done, all three must pass: `zig build test`,
`zig build -Dtarget=x86_64-windows-gnu`, `zig build lines`. The machine has
4 cores: run one heavy build at a time, never `-fno-llvm`.

## Layout

| path | what | imports |
|---|---|---|
| `src/main.zig` | entry: App, windows, menus, tray, hotkeys, wiring | everything |
| `src/app/` | app state (VeloFiles' `src/store`): tabs, prefs, history/undo, transfers, shelf, tags, launcher, session, windows; persistence | `core/`, never `ui/` |
| `src/ui/` | views, one folder per area (`shell/`, `sidebar/`, `files/`, `details/`, `quicklook/`, `launcher/`, `settings/`, `disktree/`, `dialogs/`), `theme.zig`, `icons.zig` | `app/`, `core/` (types only), myzig |
| `src/core/` | backends, one folder per VeloFiles extension: `fs/` (explorer-fs), `shell/` (os-shell), `search/` (quick-search), `preview/` (file-preview), `disktree/`, `git/`, plus `archive/`, `jobs.zig` | `platform/`, std; never `app/` or `ui/` |
| `src/platform/win32/` | Win32/COM/WinRT bindings: `com.zig`, `win32.zig`, then one file per area | std |
| `src/service/` | the index service executable (Windows) | `core/search`, `platform/` |
| `src/i18n/` | catalogs (`en.json`, `zh.json`) and the `L` catalog type | myzig.i18n |
| `src/tests.zig` | imports every area's tests; add your area's root here | |

Each area has a root file named after it (`core/fs/fs.zig`,
`ui/files/files.zig`) that re-exports its public API. Others import only
that root.

## Rules

- **Zig 0.17.0 only**: `std.process.Init`, `std.Io` (files, dirs, mutexes,
  `Io.Group`), `@Fn`, `std.lang.Type`. Load the `zig-0-17` skill when unsure.
- **No C**: no `@cImport`, no `.c` files, no C libraries. Windows APIs are
  `extern "dll" fn` declarations, `GetProcAddress`, or COM vtables via
  `platform/win32/com.zig`. Archive formats, image decoders, hashing: pure
  Zig (std has flate, zstd, xz, lzma, lzma2, sha2) or written here.
- **Every file at most 600 lines**: split by responsibility first.
- **Threads**: app state and views are main-thread only. Disk, shell,
  process and network work goes through `core/jobs.zig` (`jobs.submit`),
  whose `done` callback runs on the main thread and redraws. Never block
  the main thread on I/O larger than a stat.
- **Platforms**: Windows is the product. Core code compiles for Linux too,
  so `zig build test` runs here: put Windows-only code behind
  `builtin.os.tag == .windows` and give other systems a portable fallback
  (std.Io) or `error.Unsupported`. Tests of Windows-only code compile on
  Linux and skip (`return error.SkipZigTest`).
- **UI**: myzig immediate-mode views (`fn view(s: *T, c: *ui.Context) void`),
  myzig widgets first (see `third_party/myzig/docs/ui/*.md`); build a widget
  of our own in `src/ui/widgets/` only when myzig has none. Every string
  shown comes from the i18n catalog. Colours from `ui/theme.zig`, never
  literals in views.
- **Tests**: every module has tests; every view has `ui.Tester` tests for
  its interactions. Tests never touch files outside a temp dir, never the
  clipboard, never show a window.
- **Never** show windows, take focus or synthesize input when checking: use
  `--myzig-snapshot`, `--myzig-script`, `ui.Tester`.
- Memory: pass allocators explicitly; the app's gpa comes from `init.gpa`.
  Background results are owned by their job until `done` hands them over.

## Ownership while agents work in parallel

Each agent owns the folders named in its brief and edits nothing else,
except appending its line to `src/tests.zig` and adding new files under
`src/platform/win32/`. Shared types other areas need go in the area's root
file. If a change outside your folders is needed, write it in your final
report instead of making it.
