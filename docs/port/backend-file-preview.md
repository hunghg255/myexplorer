# Backend contract: `file-preview` (ext/file-preview)

Source: `/home/user/velofiles-ref/ext/file-preview/src` (~3.2k LOC: `lib.rs`, `inspect.rs`, `markdown.rs`, `table.rs`, `pdf.rs`, `archive.rs` (1109), `model3d/{mod,stl,obj,glb,simplify}.rs`, `types.rs`). TSX module `"file-preview"`, class `FilePreview`. Binding conventions: `backend-git.md` section 0. **All heavy methods are `async`** (worker thread, Promise); only `canPreviewImage` is sync. No events, no streams, no job handles.

## 1. Exported API

### 1.1 Enum `PreviewMode`
`"image" | "video" | "audio" | "pdf" | "model3d" | "markdown" | "code" | "text" | "table" | "binary" | "directory"`

### 1.2 Structs
- `TablePreview { headers: string[], rows: string[][], totalRows: u32, truncated: bool }` (<= 24 columns, <= 200 rows)
- `TextPreview { content: string, truncated: bool, isBinary: bool, totalBytes: f64, lineCount: u32 }`
- `FilePreviewResult { mode: PreviewMode, content: string, truncated: bool, totalBytes: f64, lineCount: u32, language: string, fileUrl: string, pdfPageCount: u32, childCount: u32, table?: TablePreview|null, model3d?: Model3dPreview|null }`
- `Model3dPreview { format: "STL"|"OBJ"|"3MF"|"GLB"|"glTF", triangleCount: u32, vertexCount: u32, objectCount: u32, sizeX: f64, sizeY: f64, sizeZ: f64, heightYup: f64, quantScale: f64, unit: "mm"|"m"|"units", generator: string, thumbnailUrl: string, decimated: bool, renderedTriangles: u32, radius: f64, meshBase64: string }`. `meshBase64` = base64 of tightly packed 12-byte vertices, 3 per triangle: `[ix:i16, iy:i16, iz:i16, pad:i16=0, r:u8, g:u8, b:u8, a:u8=255]`, LE; positions are centered at `(0, ., 0)` after Y-up conversion and normalized by `quantScale` (`i = round(clamp((v-c)/quantScale, -1, 1) * 32767)`).
- `PdfPageResult { pageIndex: u32, pageCount: u32, imageUrl: string, width: u32, height: u32 }`
- `ThreeMfSummary { title, designer, application, thumbnailUrl: string, modelCount: u32, gcodeCount: u32, imageCount: u32, totalEntries: u32, totalUncompressedBytes: f64, hasModelsDir: bool, hasMetadataDir: bool }`

### 1.3 Methods (static on `FilePreview`)
| Method | Params | Returns | Semantics |
|---|---|---|---|
| `inspect(path: string, maxBytes: u32)` | `maxBytes` clamped 256..262144 | `Promise<FilePreviewResult>` (rejects `"Cannot inspect \"P\": <io err>"`) | Decision order (`inspect.rs::inspect`): directory => `directory` + `childCount` (`read_dir` count); image ext (png jpg jpeg gif webp bmp ico) => `image` + `fileUrl`; video ext (mp4 mkv mov avi webm wmv m4v) => `video`+`fileUrl`; audio (mp3 wav flac aac m4a ogg opus wma) => `audio`+`fileUrl`; `pdf` => render page 0 at 1200 px; success => `pdf` + `fileUrl` (PNG of page 1) + `pdfPageCount`, failure => `binary`; 3D ext (stl obj glb gltf) => `model3d` (+`fileUrl` = thumbnailUrl) or `binary` on parse error; known-binary ext list (archives, media, exe/msi/dll/..., office, fonts) => `binary`; else read text (NUL byte in first block => `binary`); csv/tsv => `table` (RFC-4180 parser: quotes, `""` escapes, CRLF, skip blank rows); md/mdx => `markdown` (+ relative image rewriting, `language:"markdown"`); `languageForExt(ext)` non-empty => `code`+`language`, else `text` |
| `readText(path, maxBytes)` | same clamp | `Promise<TextPreview>` | rejects `"Path is a directory"`, `"Cannot read file: ..."`; first `limit+1` bytes read once, lossy UTF-8 decode (invalid bytes -> U+FFFD), truncated if > limit, binary if NUL present |
| `canPreviewImage(extension)` | `".png"` or `"png"` | `bool` | sync; the 7 image extensions |
| `renderPdfPage(path, pageIndex: u32, maxWidth: u32)` | `maxWidth` clamp 480..1800 | `Promise<PdfPageResult>` | page index clamped to `pageCount-1`; render width = clamp(`pageWidthPts*2`, 600, maxWidth), height proportional; output PNG cached at `%TEMP%\nsh-file-preview-pdf\<hash16>_p<N>.png` (hash = DefaultHasher over canonical path, mtime secs, page, width). Errors: `"Cannot open PDF file: .."`, `"Invalid or password-protected PDF: .."`, `"PDF document has no pages."`, `"PDF preview is currently supported on Windows."` |
| `inspectArchiveEntry(archivePath, entryName, maxBytes, password?: string)` | | `Promise<FilePreviewResult>` | formats by lowercase archive name suffix: `.zip .3mf .7z .tar .tar.gz .tgz .tar.bz2 .tbz2 .tar.xz .txz .tar.zst .tzst .rar`; entry decoded per extension: `model` in `.3mf/.zip` => streaming structural XML summary (`summarize_large_model_xml`), image entry => full bytes (<=16 MiB) cached in `%TEMP%\nsh-file-preview-entries\<hash>.<ext>` => `image`+`fileUrl`, binary (NUL) => `binary`, csv/tsv => table, md => markdown, `.model/.rels/.xml` => code lang `xml`, `.config` => json/xml/ini sniff, else per-extension language/text. Errors prefixed with machine-readable tags `ARCHIVE_PASSWORD_REQUIRED:` / `ARCHIVE_INVALID_PASSWORD:` (TS parses with `startsWith/includes`, see `store/archivePasswords.ts`, `i18n.ts`) |
| `thumbnailUrl(path)` | | `Promise<string \| null>` | only `.3mf`; looks for `metadata/thumbnail.png`, `metadata/plate_1.png`, `metadata/top_1.png`, else first `.png` containing `thumbnail` or `plate_`; cached `%TEMP%\nsh-file-preview-3mf\<hash>.png` |
| `extractEntryToTemp(archivePath, entryName, password?)` | | `Promise<string>` (absolute path) | extracts one entry to `%TEMP%\nsh-file-preview-open\<hash16>\<basename>` keeping the file name so ShellExecute picks the right handler. Errors: `"Entry “X” not found."`, `"Cannot open a directory entry externally."`, `"Invalid archive entry name: “X”"` |
| `inspect3mfSummary(path)` | | `Promise<ThreeMfSummary>` | parses ZIP central directory only (+ small XML reads of `3D/3dmodel.model` metadata Title/Designer/Application and `Metadata/slice_info.config`) |

`fileUrl`/`imageUrl`/`thumbnailUrl` format: `path_to_file_url`: `\`->`/`, each segment percent-encoded (RFC3986 unreserved + `!'()*` kept; drive `C:` kept), prefix `file:///` (or `file://` if path already starts with `/`). Markdown relative image rewriting (`markdown.rs`): `![alt](rel)` and `<img src="rel">` whose target exists relative to the md file (query/fragment stripped, canonicalized, `\\?\` stripped) become `file:///...`; http/https/file/data/mailto/`#`/absolute `/` left unchanged.

### 1.4 `language` identifiers (`languageForExt`)
rs->rust, ts->typescript, tsx->tsx, js|mjs|cjs->javascript, jsx->jsx, py->python, go, c|h->c, cc|cpp|hpp->cpp, java, cs->csharp, swift, kt->kotlin, plus the rest of the table in `inspect.rs` lines 42-70 (json, toml, yaml, html, css, sql, sh, ...). Copy that table verbatim.

## 2. Internal architecture
- `lib.rs`: each async method = `blocking(closure)` on nsh worker pool.
- `inspect.rs`: dispatch above; `read_text` single read of `limit+1` bytes.
- `table.rs`: char-by-char RFC4180 state machine; caps `MAX_COLUMNS = 24`, rows `max_rows` (200 in callers), sets `truncated`.
- `markdown.rs`: two-pass string scanner for md image syntax and html `<img>`.
- `pdf.rs`: Windows only (WinRT). Blocking `.get()` waits on every async operation. Cache-by-hash PNG files in temp (no eviction).
- `archive.rs`: read-only single-entry access for zip/3mf/7z/tar(+gz/bz2/xz/zst)/rar with password plumbing; zip entry names decoded UTF-8 -> GB18030 -> Big5 -> Shift-JIS -> fallback; tar entries stream-scanned until the entry is found (O(archive) for compressed tar); 3MF thumbnail/summary helpers; temp-file extraction; hashing for cache names uses `DefaultHasher` (SipHash; any stable 64-bit hash is fine in Zig, e.g. `std.hash.Wyhash`).
- `model3d/*`: STL (binary + ASCII), OBJ (`tobj`, triangulated, optional sibling `.mtl` diffuse color), glTF/GLB (`gltf` crate import: node hierarchy with matrix transforms, accessors, per-primitive base color factor; **no texture decoding needed**), `finalize_model`: bounds in source coords for `sizeX/Y/Z`, z-up -> y-up swap `[x,z,-y]`, recentering, quantization, `simplify_mesh` (watertight vertex clustering) when triangles > `SIMPLIFY_THRESHOLD = 400_000` down toward `TARGET_TRIANGLES = 280_000`, default palette for uncolored objects, `encode_base64`.
- No caches in memory; temp-file caches only. No threads/jobs/cancellation beyond the worker call.

## 3. OS APIs used (exhaustive)
- **WinRT (PDF only)**, via windows-rs 0.58 features `Data_Pdf, Foundation, Storage, Storage_Streams`:
  - Runtime: `RoInitialize`/`CoInitializeEx(MTA)` on the worker thread, `RoGetActivationFactory`, `RoActivateInstance`, `WindowsCreateString`/`WindowsDeleteString`/`WindowsGetStringRawBuffer` (combase.dll / api-ms-win-core-winrt-*). 
  - Classes: `Windows.Storage.StorageFile` (static `GetFileFromPathAsync(HSTRING)` -> `IAsyncOperation<StorageFile>`), `Windows.Data.Pdf.PdfDocument` (static `LoadFromFileAsync(IStorageFile)` -> `IAsyncOperation<PdfDocument>`; props `PageCount`; method `GetPage(u32)`), `Windows.Data.Pdf.PdfPage` (`Size` (`Windows.Foundation.Size` f32 x2), `RenderWithOptionsToStreamAsync(IRandomAccessStream, PdfPageRenderOptions)` -> `IAsyncAction`), `Windows.Data.Pdf.PdfPageRenderOptions` (activatable; `SetDestinationWidth(u32)`), `Windows.Storage.Streams.InMemoryRandomAccessStream` (activatable; `Size`, `GetInputStreamAt(0)`), `Windows.Storage.Streams.DataReader` (static `CreateDataReader(IInputStream)`; `LoadAsync(u32)` -> `IAsyncOperation<u32>`; `ReadBytes(u8[])`).
  - Interfaces to hand-write as vtables: `IInspectable` (IID `AF86E2E0-B12D-4C6A-9C5A-D7AA65101E90`), `IAsyncInfo` (`00000036-0000-0000-C000-000000000046`), `IAsyncOperation<T>` / `IAsyncAction` (+ completed-handler delegates; simplest: poll `IAsyncInfo::get_Status` with `Sleep(1)` instead of implementing a delegate COM object), `IStorageFileStatics`, `IPdfDocumentStatics`, `IPdfDocument`, `IPdfPage`, `IPdfPageRenderOptions`, `IRandomAccessStream`, `IInputStream`, `IDataReaderStatics`, `IDataReader`. **Parameterized-generic IIDs (`IAsyncOperation<PdfDocument>` etc.) are computed with the WinRT pinterface UUIDv5 algorithm; the plain interface IIDs are not present in the Rust source (windows-rs generates them) - take them from `Windows.Data.winmd`/`windows.data.pdf.h` in the Windows SDK at port time.**
- Plain Win32 / std: `GetTempPath2/GetTempPathW`, `CreateDirectoryW`, `GetFileAttributesEx` (mtime), `CreateFileW`/`ReadFile`/`WriteFile`, `GetFinalPathNameByHandleW` (the `canonicalize()` + `\\?\` strip).
- Text encodings: none at runtime except zip name decoding (see deps).
- No registry, no shell COM, no pipes, no services.

## 4. Crate dependencies
| Crate | Use | Zig replacement |
|---|---|---|
| `nsh-core` | bindings | myzig |
| `zip` 2 (`deflate`, `aes-crypto`) | read ZIP/3MF central directory, entries, ZipCrypto + WinZip AES-128/192/256 decrypt | hand-written ZIP reader (central directory, EOCD64, data descriptors) + `std.compress.flate` for method 8 (stored=0, deflate=8; no zstd/bzip2/deflate64 compiled in) + ZipCrypto (hand, 12-byte header, 3 CRC32 keys) + WinZip AES: `std.crypto.pwhash.pbkdf2` (HMAC-SHA1, 1000 iter, salt 8/12/16, 2-byte verifier) + `std.crypto.core.aes` CTR (little-endian counter, **not** std CTR) + `std.crypto.auth.hmac.HmacSha1` (10-byte auth code). Medium effort, no gap |
| `tar` 0.4 | tar entry iteration | hand-written ustar/pax/GNU longname parser (`std.tar` can iterate; prefer `std.tar.Iterator`) |
| `flate2` 1 | gzip/zlib | `std.compress.flate` (gzip container) |
| `bzip2-rs` 0.1 | `.tar.bz2` decode | **Hard gap**: no bzip2 in std. Options: (a) hand-write bzip2 decoder (~400-500 lines: bit reader, Huffman tables, MTF/RLE2, inverse BWT, RLE1, CRC; no entropy coding beyond static Huffman, well specified) - recommended; (b) shell to `%SystemRoot%\System32\tar.exe` (bsdtar/libarchive, present on Win10 1803+) with `-xOf archive entry` to stdout for preview only |
| `lzma-rust2` 0.26 | XZ/LZMA/LZMA2 decode (and encode in explorer-fs) | `std.compress.xz` / `std.compress.lzma` (decode). Verify against the Zig 0.17 std source whether raw LZMA2 chunk streams (needed for 7z) and xz BCJ filters are public; if not, hand-write the LZMA2 chunk layer on top of the std LZMA decoder |
| `ruzstd` 0.7 | zstd decode | `std.compress.zstd` |
| `sevenz-rust2` 0.27 (`deflate`) | read 7z (headers, LZMA/LZMA2/BCJ/Deflate/AES) | **Hard gap**: hand-write 7z container reader (signature header, encoded/plain header, folders, coders graph, substreams, CRCs) ~600 lines, + `std.compress.lzma` for LZMA/LZMA2, `std.compress.flate` raw deflate (coder 04 01 08), 7zAES (`06F10701`: SHA-256 iterated `2^NumCyclesPower` over password UTF-16LE+salt -> AES-256-CBC, `std.crypto`), BCJ x86/ARM filters hand-written (~100 lines). PPMd7 and Bzip2/Delta coders: skip PPMd (rare) or hand-write; bzip2 shares the gap above |
| `unrar-rs` 0.16 (`crypto-rust`) | read RAR (incl. password) | **Hardest gap**: RAR3 (LZ + PPMd var.H + VM filters) and RAR5 (LZ + delta/E8/ARM filters) decoders + AES (RAR3: SHA-1 based KDF + AES-128-CBC, RAR5: PBKDF2-HMAC-SHA256 + AES-256-CBC) are large (order of 2-3k lines each if hand-written; the unrar license forbids using its source to build a RAR compressor - review it before porting any unrar code). The exact backend of `unrar-rs` 0.16/`crypto-rust` was not inspected (crate source not in the reference tree). Pragmatic approach: use the built-in `%SystemRoot%\System32\tar.exe` (libarchive reads RAR4/RAR5 and 7z; no encrypted RAR, no password flag for RAR) for non-encrypted RAR/7z fallbacks, otherwise optional detection of installed `7z.exe` (`C:\Program Files\7-Zip\7z.exe`, same as explorer-fs does), otherwise return `"Unsupported archive"`; defer native RAR to a later milestone |
| `encoding_rs` 0.8 | zip name decoding GB18030/Big5/Shift-JIS (+UTF-8 check) | kernel32 `MultiByteToWideChar(CP_ACP-style code pages 54936 GB18030, 950 Big5, 932 Shift-JIS, MB_ERR_INVALID_CHARS)` then UTF-16 -> UTF-8 (`std.unicode`); built into Windows, no tables to embed |
| `tobj` 4 | OBJ + MTL parsing, triangulation | hand-written (~200 lines): `v`, `f` (v, v/vt, v//vn, v/vt/vn, negative indices, fan-triangulate n-gons), `usemtl`, `mtllib` (+ `Kd` diffuse), `o/g` object counting |
| `gltf` 1 (`import`, `utils`) | glTF/GLB parse, buffer/accessor decoding, node transforms | `std.json` for the JSON chunk + hand-written GLB chunk reader (12-byte header, JSON chunk 0x4E4F534A, BIN 0x004E4942), base64 `data:` buffers (`std.base64`), external `.bin` buffers, accessor/bufferView/byteStride, node TRS/matrix composition over the default (or first) scene, **only primitive mode 4 (TRIANGLES) is used by the source** (others skipped), positions + optional indices (u8/u16/u32) + `pbrMetallicRoughness.baseColorFactor` (pure-white unmaterialed primitives get a palette tint); ignore images/textures/animations/skins. `gltf::import` also loads+decodes images; the port should skip that. ~400 lines |
| `windows` 0.58 (`Data_Pdf, Foundation, Storage, Storage_Streams`) | PDF | hand-written WinRT vtables, above |

Also needed locally in Zig (no crate in Rust because it is hand-rolled there): base64 (`std.base64`), PNG writer not needed here.

## 5. TSX call sites
| TS method | Prod call sites (file: count) | Total prod | Test refs |
|---|---|---|---|
| `inspect` | components/DetailsPane.tsx: 1, components/QuickLookModal.tsx: 1 | 2 | 0 |
| `readText` | components/DetailsPane.tsx: 1 | 1 | 6 |
| `canPreviewImage` | - (UNUSED by UI) | 0 | 0 |
| `renderPdfPage` | components/preview/PdfPreview.tsx: 1 | 1 | 0 |
| `inspectArchiveEntry` | components/DetailsPane.tsx: 1, components/QuickLookModal.tsx: 1 | 2 | 0 |
| `thumbnailUrl` | components/DetailsPane.tsx: 1 | 1 | 0 |
| `extractEntryToTemp` | store/actionsArchive.ts: 1 | 1 | 0 |
| `inspect3mfSummary` | components/file-list/ArchiveHeaderBanner.tsx: 1 | 1 | 0 |

Total prod call sites: 9. Files importing `"file-preview"` (value or type imports, non-test): 7.

Importers: components/DetailsPane.tsx, components/Model3dViewer.tsx, components/QuickLookModal.tsx, components/file-list/ArchiveHeaderBanner.tsx, components/preview/PdfPreview.tsx, components/preview/TablePreview.tsx, store/actionsArchive.ts

`components/Model3dViewer.tsx` / `components/preview/TablePreview.tsx` import only the types (`Model3dPreview`, `TablePreview`) - the WebGL2 viewer consumes `meshBase64` directly. If the Zig host replaces the webview-based viewer, `Model3dPreview` can be reduced to raw `[]u8` vertex data.

## 6. Porting notes / risks
- Core inspect/read_text/table/markdown/language paths are trivial. Risk concentrates in (1) archive formats, shared 1:1 with explorer-fs (build **one** Zig `archive` module used by both extensions), (2) WinRT PDF with no helper libs, (3) glTF/GLB importer.
- PDF fallback if WinRT hand-binding is too costly early: return `binary` for pdf (this is already the behavior on render failure), so the UI degrades gracefully.
- Keep error-tag strings `ARCHIVE_PASSWORD_REQUIRED:` and `ARCHIVE_INVALID_PASSWORD:` byte-exact (TS matches them).
- Temp cache dirs use fixed names (`nsh-file-preview-pdf`, `-3mf`, `-entries`, `-open`); consider renaming but TSX does not depend on them (only on returned URLs).
