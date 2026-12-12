# Backend port summary

Detailed contracts: backend-<ext>.md in this directory. All six extensions expose a sync/async request-response API plus job-id polling; there are no pushed events, channels or callbacks (conventions in backend-git.md section 0).

| Extension | Size (Rust LOC) | TSX API surface | Difficulty (1-5) | Key risks | Port order |
|---|---|---|---|---|---|
| git | ~2.8k | see backend-git.md | 2 | Spawns git.exe and parses porcelain v2; overlapped ReadDirectoryChangesW watcher (16 repo limit, 320/1400 ms debounce); no crate deps | 1 |
| disk-tree | ~3.0k | 10 sync methods | 2 | Scan engine with MFT-free walk, GetCompressedFileSizeW, retention of 6 scans/30 min; treemap heuristics | 2 |
| file-preview | ~3.2k | 8 async methods | 4 | Archive readers (shared with explorer-fs), bzip2/7z/rar gaps, WinRT PDF via hand-written vtables, glTF/OBJ parsers, encoding_rs replacement | 3 (text/table/markdown/image first, then archive and 3D, PDF last) |
| explorer-fs | ~8.9k | 58 methods | 4 | Archive formats: 7z read/write, RAR, bzip2 decode, LZMA2/xz encoder, ZipCrypto and WinZip AES; job engine; watcher | 4 (build shared archive module here) |
| quick-search | ~5.4k | 14 methods | 5 | NTFS USN/MFT scanning (FSCTL 0x900F4, 0x900B3, 0x900BB), second executable VeloFilesIndexService.exe as a Windows service, named pipe `\\.\pipe\velofiles-index-v1` with SDDL, pinyin data table | 5 |
| os-shell | ~8.9k | 49 methods | 5 | Hand-written COM surface: IContextMenu/IExplorerCommand/packaged verbs, IFileOperation sink, OLE drag IDropSource/IDataObject servers, IShellWindows proxy, STA thread discipline | 6 (start with registry/drive/icon/open pieces, COM menus last) |

## Dependency gaps (all extensions)
| Gap | Needed by | Approach |
|---|---|---|
| bzip2 decode | explorer-fs, file-preview | Hand-write (~400-500 lines) or System32\tar.exe |
| 7z read/write, LZMA2 encoder, 7zAES, BCJ | explorer-fs, file-preview | Hand-write reader on std.compress.lzma; writer via Copy coder or hand-written LZMA encoder; or shell out to installed 7z.exe |
| RAR3/RAR5 (incl. encrypted) | explorer-fs, file-preview | tar.exe or installed 7z.exe, or defer; check unrar license |
| zip (read/write, ZipCrypto, WinZip AES) | explorer-fs, file-preview | Hand-written on std.compress.flate and std.crypto |
| xz/lzma encode | explorer-fs (tar.xz, 7z) | None in std; hand-write or store-only fallback |
| pinyin table | quick-search | Generate offline from Unihan |
| WinRT PDF rendering | file-preview | Hand-written vtables; take IIDs from the SDK winmd |
| glTF/GLB, OBJ | file-preview | Hand-write; skip image decoding |
| encoding_rs | explorer-fs, file-preview | MultiByteToWideChar (54936, 950, 932) |
| windows crate bindings | os-shell, quick-search, git, disk-tree | Hand-written extern decls and COM vtables |
| serde_json, sha2 | several | std.json, std.crypto |

## Recommended order rationale
git and disk-tree are self-contained with no dependency gaps and validate the job/poll plumbing. file-preview then drives the shared archive module, which explorer-fs reuses. quick-search and os-shell are last because of the service/pipe/USN work and the COM server objects. Plan the shared `archive` module early since it is the largest single dependency risk.
