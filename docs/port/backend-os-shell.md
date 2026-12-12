# Backend port notes: os-shell

Source: /home/user/velofiles-ref/ext/os-shell (~8.9k LOC Rust). One `#[module]` class `OsShell`, 49 pub fns. Binding conventions are in backend-git.md section 0. No pushed events: trash jobs use `pollTrashJob`; shell menus use a session id held until `releaseShellMenu`; everything else is request/response. All shell/COM work is marshalled onto one dedicated STA thread.

## 1. API contract

### 1.1 Types
| Type | Fields |
|---|---|
| DriveInfo | label, path, totalBytes, freeBytes |
| CloudDriveItem | provider, label, path |
| WslDistroItem | name, path (`\\wsl.localhost\<name>`), version (1 or 2), isDefault |
| TrashItem | id, name, originalPath, originalDir, isDir, size, deletedMs |
| TrashJobProgress | jobId, state ("running","done","cancelled","error"), totalItems, processedItems, totalBytes, processedBytes, currentName, error? |
| SystemIconRequest | key, path, isDir, extension |
| SystemIconResult | key, uri? (`data:image/png;base64,...`) |
| ExternalDragResult | effect ("copy","move","link","none"), cancelled |
| ShellMenuResult | sessionId (f64), itemsJson (string, JSON of ShellMenuItem tree) |
| ShellMenuItem (JSON inside itemsJson) | key, id, label, shortcut?, verb, iconUri?, enabled, separator, source, children[] ; ids 1..0x7FFF = IContextMenu, >= 0x10000 = IExplorerCommand |
| PinnedFolder | label, path |
| ShellIntegrationStatus | available, exePath, defaultFolderHandler, winEHandler |

### 1.2 Methods (S = sync on UI thread, A = async worker, J = job start)
| Method | Params | Returns | Kind |
|---|---|---|---|
| drives / drivesAsync | - | DriveInfo[] | S / A |
| cloudDrives / cloudDrivesAsync | - | CloudDriveItem[] | S / A |
| wslDistros / wslDistrosAsync | - | WslDistroItem[] | S / A |
| trashEntries / trashEntriesAsync | paths | u32 | S / A |
| startTrashJob | paths | jobId u32 | J |
| pollTrashJob | jobId | TrashJobProgress or null | S |
| cancelTrashJob / releaseTrashJob | jobId | void | S |
| cancelAllTrashJobs | - | void | S |
| listTrash | - | TrashItem[] | A |
| restoreTrashItems / deleteTrashItems | ids: string[] | u32 | A |
| emptyTrash | - | void | A |
| systemIcon | path, isDir, extension | string or null (data URI) | S |
| systemIconsBatch | requests: SystemIconRequest[] | SystemIconResult[] | A |
| openExternal | path or url | void | S |
| openWithDialog | path | void | S |
| startExternalFileDrag | paths | ExternalDragResult | A |
| openInTerminal | dir | void | S |
| openInVsCode | path | void | S |
| resolveShortcutTarget | path | string or null | S |
| runAsAdministrator | path | void | S |
| setDesktopWallpaper | path | void | S |
| revealInFileExplorer | path | void | S |
| showSystemProperties | path | void | S |
| pickFolder | initialDir, title | string or null | A |
| queryShellMenu | paths, background: bool, extended: bool | ShellMenuResult | A |
| invokeShellMenuItem | sessionId f64, itemId u32, x i32, y i32 | string (verb result, "rename" for rename verb) | A |
| releaseShellMenu | sessionId f64 | void | S |
| releaseAllShellMenus | - | void | S |
| showNativeContextMenu | paths, background, extended | string (verb) | A |
| windowsQuickAccess | - | PinnedFolder[] | A |
| windowsQuickAccessMtime | - | f64 | S |
| nameSortRanks | names: string[] | u32[] (rank per input) | S |
| systemFonts | - | string[] | A |
| shellIntegrationStatus | - | ShellIntegrationStatus | S |
| launchArgs | - | string[] | S |
| captureShellSelection | folder | string[] | A |
| setDefaultFolderHandler / setWinEHandler | enabled | bool | S |
| osVersionLabel | - | string or null | S |
| writeLog | level, scope, message | void | S |
| logDirPath | - | string | S |
| recentLogs | maxLines, errorsOnly | string | S |
| trimMemory | - | void | S |

### 1.3 Byte-exact strings
- `RECYCLE_TOO_LARGE:<limitBytes>` and `RECYCLE_UNAVAILABLE:` (trash errors; matched in store/actionsDelete.ts).
- `UNAVAILABLE: packaged release build required` (default handler setters in a dev host).
- Dev host detection: exe stem is nsh, nsh-*, nsh_*, cargo, test, runner. `launchArgs` returns argv[1..] only for the packaged exe.

## 2. Internal architecture (per file)
- lib.rs: module shell, installs a std panic hook at registration (scope `rust-panic`).
- sta.rs: dedicated thread "velofiles-shell-sta": OleInitialize, window class `VeloFiles.ShellOwner`, hidden owner window (WS_EX_TOOLWINDOW, WS_POPUP), message loop; jobs posted with WM_APP+1 and a closure queue; call-with-timeout wrapper (8 s for menus, 3 s for shortcut). `pin_com_module` pins shell-extension DLLs (GetModuleHandleExW with FLAG_PIN | FROM_ADDRESS on vtable[0]) so unloading does not crash. Thread-local MENU_HOOK routes WM_* menu messages to IContextMenu2/3.
- drives.rs: enumerates drives; label `"<volume> (X:)"` or `"Local Disk (X:)"`.
- fonts.rs: font-family enumeration, skips italic and names starting with `@`, dedups, sorts.
- sort.rs: natural-order rank via CompareStringEx.
- os_info.rs: Windows version label from registry; build >= 22000 means Windows 11.
- icons.rs: shell icon to PNG data URI; own PNG encoder (stored-deflate zlib, crc32, adler32) and base64. Cache keys `__dir__`, `__file__`, `ext:<ext>`, `file:<path>` (per-file for exe, ico, lnk, url, cur, scr, appref-ms); per-file cap 256; icons over 256 px rejected; UNC/WSL paths use attribute-only lookup (USEFILEATTRIBUTES). Batch runs on a COM-initialised worker.
- open.rs: process spawns and shell verbs (below). resolveShortcutTarget tries read_link first, then COM ShellLink on STA.
- drag_out.rs: one-shot thread "velofiles-ole-drag"; only starts if the left button is physically down. Implements COM servers in Rust (IDropSource, IDataObject). Uses SHCreateDataObject when all paths share a parent; otherwise a custom CF_HDROP data object.
- default_handler.rs: HKCU registry writes to become the default folder handler and Win+E handler; dev-host guard.
- quick_access.rs: current impl spawns powershell.exe; the port should enumerate the Quick Access shell namespace via IShellFolder instead. mtime of the AutomaticDestinations file is the change token.
- cloud_wsl.rs: registry/env/folder probes for OneDrive, Dropbox, iCloud, etc. and WSL distros.
- trash.rs: recycle bin listing/restore/delete parsing `$Recycle.Bin` directly, recycle via IFileOperation with a guard sink that refuses permanent deletion, preflight against the volume recycle policy, thread-per-job registry with cancel flag and atomics.
- context_menu.rs: builds shell context menus on the STA thread, converts to JSON tree with PNG icons, holds live sessions in a map until released. 8 s timeout.
- packaged_verbs.rs: discovers Windows 11 packaged (MSIX) context menu verbs, 60 s cache.
- open_in_folder.rs: captures the selection of the Explorer window that launched the app (registers a fake shell window).
- logging.rs: file log `%LocalAppData%\VeloFiles\logs\velofiles.log`, 2 MiB max, 2 rotated files, message cap 4096 chars, scope cap 64, tail read 256 KiB.
- trimMemory: clears the per-file icon cache then SetProcessWorkingSetSize(GetCurrentProcess(), -1, -1).

## 3. OS APIs (exhaustive by file)
CLSIDs/IIDs below are from memory of the SDK and MUST be verified against the SDK headers (shobjidl_core.h, shlobj_core.h, objidl.h, exdisp.h) before use.

### 3.1 Win32 functions
- drives: GetLogicalDrives, GetDiskFreeSpaceExW, GetVolumeInformationW.
- fonts: GetDC, EnumFontFamiliesExW (LOGFONTW, DEFAULT_CHARSET), ReleaseDC.
- sort: CompareStringEx (locale NULL, NORM_IGNORECASE 1 | SORT_DIGITSASNUMBERS 8; CSTR_LESS_THAN 1, CSTR_GREATER_THAN 3).
- os_info: RegOpenKeyExW, RegQueryValueExW on HKLM `SOFTWARE\Microsoft\Windows NT\CurrentVersion`: CurrentBuildNumber, CurrentBuild, DisplayVersion, ReleaseId.
- sta: OleInitialize, RegisterClassW, CreateWindowExW, GetMessageW, TranslateMessage, DispatchMessageW, PostMessageW, GetModuleHandleExW.
- icons: CoInitializeEx(COINIT_APARTMENTTHREADED | COINIT_DISABLE_OLE1DDE), CoUninitialize, SHGetFileInfoW (SHGFI_ICON 0x100 | SHGFI_LARGEICON | SHGFI_USEFILEATTRIBUTES 0x10), DestroyIcon, GetIconInfo, GetObjectW, GetDC, ReleaseDC, GetDIBits (32 bpp top-down BI_RGB; use the mask bitmap when alpha is all zero), DeleteObject.
- open: CreateProcessW-equivalent spawns with CREATE_NO_WINDOW 0x08000000: `cmd /C start "" <path>`; `rundll32.exe shell32.dll,OpenAs_RunDLL <path>`; terminals in order `wt.exe -d <dir>`, `pwsh.exe`, `powershell.exe`, `cmd /K`; VS Code at `%LOCALAPPDATA%\Programs\Microsoft VS Code\Code.exe`, `%ProgramFiles%`, `%ProgramFiles(x86)%`, else `cmd /C code`. ShellExecuteExW verb `runas`; ShellExecuteExW verb `properties` with SEE_MASK_INVOKEIDLIST (STA); SystemParametersInfoW(SPI_SETDESKWALLPAPER, UPDATEINIFILE | SENDCHANGE); ILCreateFromPathW, SHOpenFolderAndSelectItems (fallback `explorer.exe /select,<path>`, also used when VeloFiles is the default folder handler); CoInitializeEx, CoCreateInstance, SHCreateItemFromParsingName, CoTaskMemFree, GetForegroundWindow.
- drag_out: OleInitialize, GetAsyncKeyState(VK_LBUTTON), SHCreateDataObject, ILCreateFromPathW, ILFindLastID, CoTaskMemFree, SHDoDragDrop (allowed COPY|MOVE|LINK) with fallback DoDragDrop (DRAGDROP_S_DROP), SHCreateStdEnumFmtEtc, GetForegroundWindow, GetWindowThreadProcessId, SendMessageTimeoutW(WM_CANCELMODE, 250 ms), AttachThreadInput, GetCurrentThreadId, GetCurrentProcessId, GlobalAlloc, GlobalLock, GlobalUnlock (DROPFILES header length 20, wide chars).
- default_handler: RegCreateKeyW, RegSetValueExW, RegDeleteKeyW (only empty keys, prune parents), RegOpenKeyExW, RegQueryValueExW, SHChangeNotify(SHCNE_ASSOCCHANGED, SHCNF_IDLIST); GetModuleFileNameW / current_exe.
- cloud_wsl: RegEnumKeyExW, RegQueryValueExW (REG_SZ, REG_EXPAND_SZ, REG_DWORD), ExpandEnvironmentStrings semantics.
- trash: OpenProcessToken, GetTokenInformation(TokenUser), ConvertSidToStringSidW, LocalFree; SHEmptyRecycleBinW(SHERB_NOCONFIRMATION | SHERB_NOPROGRESSUI | SHERB_NOSOUND); CoInitializeEx, CoCreateInstance, SHCreateItemFromParsingName; GetVolumePathNameW, GetDriveTypeW (REMOTE 4, CDROM 5, RAMDISK 6 mean no recycle), GetVolumeNameForVolumeMountPointW, RegGetValueW.
- context_menu: SHParseDisplayName, SHBindToObject, SHBindToParent, SHGetDesktopFolder, SHCreateDefaultContextMenu(DEFCONTEXTMENU), ILFindLastID, CreatePopupMenu, DestroyMenu, GetMenuItemCount, GetMenuItemInfoW (MIIM_*; MFT_SEPARATOR, MFT_OWNERDRAW; MFS_DISABLED, MFS_CHECKED), TrackPopupMenuEx(TPM_RETURNCMD | TPM_RIGHTBUTTON), SetForegroundWindow, PostMessageW(WM_NULL), GetDIBits for menu bitmaps, LoadLibraryW("uxtheme.dll") + GetProcAddress ordinal 135 (SetPreferredAppMode(1)) and ordinal 136 (FlushMenuThemes); CMINVOKECOMMANDINFOEX with CMIC_MASK_UNICODE | CMIC_MASK_PTINVOKE, nShow SW_SHOWNORMAL; menu messages WM_INITMENUPOPUP, WM_DRAWITEM, WM_MEASUREITEM, WM_MENUCHAR.
- packaged_verbs: RegOpenKeyExW, RegEnumKeyExW, RegEnumValueW, RegGetValueW, CoCreateInstance(clsid, CLSCTX_INPROC_SERVER | CLSCTX_LOCAL_SERVER), LoadLibraryW, GetProcAddress("DllGetClassObject"), SHCreateShellItemArrayFromIDLists, SHLoadIndirectString (`ms-resource:` strings), file I/O for AppxManifest.xml and MRT png scale variants.
- open_in_folder: DwmSetWindowAttribute(DWMWA_CLOAK), CreateWindowExW, GetMessageW loop with WM_TIMER, SetTimer/KillTimer, SHCreateItemFromIDList, ILCombine, ILGetSize, ILIsEqual, SHParseDisplayName, SHGetDesktopFolder, CoCreateInstance(ShellWindows, CLSCTX_LOCAL_SERVER), CoTaskMemFree.
- logging / memory: file I/O, SetProcessWorkingSetSize, GetCurrentProcess.

### 3.2 Registry keys
- HKLM `SOFTWARE\Microsoft\Windows NT\CurrentVersion` (CurrentBuildNumber, CurrentBuild, DisplayVersion, ReleaseId).
- HKCU default handler: `Software\Classes\Folder\shell\open\command`, `Software\Classes\Folder\shell\explore\command`, `Software\Classes\Directory\shell\open\command`, `Software\Classes\CLSID\{52205fd8-5dfb-447d-801a-d0b52f2e83e1}\shell\opennewwindow\command`. Default value `"<exe>" "%1"` (Win+E key: `"<exe>"`) plus an empty string value `DelegateExecute`.
- HKCU cloud: `Software\Microsoft\OneDrive\Accounts\<acct>` (UserFolder, DisplayName); `Software\Microsoft\Windows\CurrentVersion\Explorer\Desktop\NameSpace\{clsid}` with `Software\Classes\CLSID\{clsid}` (System.IsPinnedToNameSpaceTree, `Instance\InitPropertyBag` TargetFolderPath).
- HKCU WSL: `Software\Microsoft\Windows\CurrentVersion\Lxss` (DefaultDistribution; per-GUID subkeys: State == 1, DistributionName, Version, Flags bit 0x8 means WSL2).
- HKCU recycle policy: `Software\Microsoft\Windows\CurrentVersion\Explorer\BitBucket\Volume\{guid}` values NukeOnDelete, MaxCapacity (MB).
- Packaged verbs: `Software\Classes\Local Settings\Software\Microsoft\Windows\CurrentVersion\AppModel\Repository\Packages` (PackageRootFolder, plus PackagedCom Class entries) and `Software\Microsoft\Windows\CurrentVersion\Shell Extensions\Blocked`.
- Files/env: Dropbox info.json under %APPDATA% and %LOCALAPPDATA% `\Dropbox`; %USERPROFILE% folder probing (iCloudDrive, Dropbox, Google Drive, Proton Drive, MEGA, Box, Nextcloud, ownCloud, Nutstore, Synology Drive, pCloud, BaiduNetdisk and others); env OneDriveConsumer, OneDriveCommercial, OneDrive; `%APPDATA%\Microsoft\Windows\Recent\AutomaticDestinations\f01b4d95cf55d32a.automaticDestinations-ms` (mtime only); `<drive>\$Recycle.Bin\<user SID>\$I*` and `$R*` (format: $I v1 path at offset 24 in a 520-byte field; v2 u32 char length at 24, path at 28); `%ProgramFiles%\WindowsApps\<PackageFullName>` for sparse packages.
- Shell namespace: Quick Access `shell:::{679f85cb-0220-4080-b29b-5540cc05aab6}`.

### 3.3 COM classes and interfaces (verify against SDK headers)
| Name | GUID |
|---|---|
| CLSID_ShellLink | 00021401-0000-0000-C000-000000000046 |
| IShellLinkW | 000214F9-0000-0000-C000-000000000046 |
| IPersistFile | 0000010b-0000-0000-C000-000000000046 |
| CLSID_FileOpenDialog | DC1C5A9C-E88A-4DDE-A5A1-60F82A20AEF7 |
| IFileOpenDialog | D57C7288-D4AD-4768-BE02-9D969532D960 |
| IShellItem | 43826D1E-E718-42EE-BC55-A1E261C37BFE |
| IShellItemArray | B63EA76D-1F85-456F-A19C-48159EFA858B |
| CLSID_FileOperation | 3AD05575-8857-4850-9277-11B85BDB8E09 |
| IFileOperation | 947AAB5F-0A5C-4C13-B4D6-4BF7836FC9F8 |
| IFileOperationProgressSink (we implement) | 04B0F1A7-9490-44BC-96E1-4296A31252E2 |
| IContextMenu | 000214E4-0000-0000-C000-000000000046 |
| IContextMenu2 | 000214F4-0000-0000-C000-000000000046 |
| IContextMenu3 | BCFCE0A0-EC17-11D0-8D10-00A0C90F2719 |
| IExplorerCommand | A08CE4D0-FA25-44AB-B57C-C7B1C323E0B9 |
| IShellFolder | 000214E6-0000-0000-C000-000000000046 |
| CLSID_ShellWindows | 9BA05972-F6A8-11CF-A442-00A0C90A8F39 |
| IShellWindows | 85CB6900-4D95-11CF-960C-0080C7F4EE85 |
| IDropSource (we implement) | 00000121-0000-0000-C000-000000000046 |
| IDataObject (we implement) | 0000010E-0000-0000-C000-000000000046 |
| IEnumFORMATETC | 00000103-0000-0000-C000-000000000046 |
| IClassFactory | 00000001-0000-0000-C000-000000000046 |
| IServiceProvider (we implement) | 6D5140C1-7436-11CE-8034-00AA006009FA |
| IShellView (we implement) | 000214E3-0000-0000-C000-000000000046 |
| IFolderView (we implement) | CDE725B0-CCC9-4519-917E-325D72FAB4CE |
| IWebBrowserApp (we implement) | 0002DF05-0000-0000-C000-000000000046 |
| IDispatch | 00020400-0000-0000-C000-000000000046 |
| IQueryAssociations | c46ca590-3c3f-11d2-bee6-0000f805ca57 |
| Win+E CLSID (registry only) | {52205fd8-5dfb-447d-801a-d0b52f2e83e1} |

COM server objects the Zig port must hand-implement as vtable structs with refcounts: IDropSource, IDataObject (CF_HDROP with GetData, GetDataHere, QueryGetData, GetCanonicalFormatEtc, SetData, EnumFormatEtc via SHCreateStdEnumFmtEtc, DAdvise family returning OLE_E_ADVISENOTSUPPORTED), IFileOperationProgressSink (RecycleGuardSink: PreDeleteItem checks TSF_DELETE_RECYCLE_IF_POSSIBLE 0x80 and returns E_ABORT otherwise; maps COPYENGINE_E_RECYCLE_* HRESULTs 0x80270035..0x80270039: UNKNOWN_ERROR, BIN_NOT_FOUND, SIZE_TOO_BIG, FORCE_NUKE, PATH_TOO_LONG), and the ShellSelectionProxy for open_in_folder (IWebBrowserApp, IDispatch, IServiceProvider, IShellView, IFolderView; most methods E_NOTIMPL; the useful ones are SelectItem and SelectAndPositionItems which capture PIDLs). IFileOperation flags: FOF_ALLOWUNDO | FOFX_RECYCLEONDELETE | FOFX_EARLYFAILURE | FOF_SILENT | FOF_NOCONFIRMATION | FOF_NOERRORUI. Folder dialog options: FOS_PICKFOLDERS | FOS_FORCEFILESYSTEM | FOS_NOCHANGEDIR | FOS_PATHMUSTEXIST; result via SIGDN_FILESYSPATH; ERROR_CANCELLED means null. IShellWindows::RegisterPending(tid, loc_var, empty, SWC_BROWSER) and Register(dispatch, hwnd, SWC_BROWSER), then Revoke. Timing: MAX_WAIT_MS 3000, SETTLE_AFTER_SELECT 160 ms, POLL_TICK_MS 40. Context menu command id ranges: IContextMenu 1..0x7FFF (CMF_NORMAL | CMF_EXPLORE | CMF_CANRENAME, plus CMF_EXTENDEDVERBS when `extended`); IExplorerCommand ids from 0x10000. Verb names via GetCommandString(GCS_VERBW). No WinRT classes are used in os-shell. No named pipes or services.

Trash preflight: if volume recycle is disabled/NukeOnDelete, error `RECYCLE_UNAVAILABLE:`; a 120 ms budgeted size scan (checked every 256 entries) comparing against MaxCapacity yields `RECYCLE_TOO_LARGE:<limitBytes>`.

## 4. Crate dependencies
| Crate | Use | Zig replacement |
|---|---|---|
| nsh-core | module binding | myzig |
| serde 1 + serde_json 1 | ShellMenuItem tree JSON | std.json (or manual writer) |
| windows-core 0.58, windows 0.58 (features: implement, Foundation, Dwm, Gdi, FileSystem, Com, StructuredStorage, LibraryLoader, Memory, Ole, Registry, SystemServices, Threading, Variant, Controls, KeyboardAndMouse, Shell, Shell_Common, WindowsAndMessaging) | all Win32/COM bindings and the `#[implement]` COM server macro | HARD (volume, not conceptual): hand-write extern declarations (user32, gdi32, shell32, ole32, oleaut32, advapi32, kernel32, dwmapi, shlwapi, uxtheme) and COM vtable structs, including server-side vtables with QueryInterface/AddRef/Release. Types needed: GUID, HRESULT, PIDL, VARIANT (IShellWindows::RegisterPending), DROPFILES, FORMATETC, STGMEDIUM, CMINVOKECOMMANDINFOEX, DEFCONTEXTMENU, MENUITEMINFOW, BITMAPINFO, ICONINFO, SHFILEINFOW, SHELLEXECUTEINFOW. |
| (internal) PNG + base64 | hand-rolled already | port as is (stored deflate) or use std.compress.flate |
| powershell.exe (quick_access) | Quick Access enumeration | replace with IShellFolder enumeration of the shell namespace |

## 5. TSX call sites
Generated by grep of src/**, App.tsx (tests counted separately).

| TS method | Prod call sites (file: count) | Total prod | Test refs |
|---|---|---|---|
| `drives` | store/tabsHelpers.ts: 1 | 1 | 1 |
| `drivesAsync` | store/tabsHelpers.ts: 1 | 1 | 2 |
| `cloudDrives` | - (only `cloudDrivesAsync` used; sync variant UNUSED) | 0 | 0 |
| `cloudDrivesAsync` | store/tabsHelpers.ts: 1 | 1 | 2 |
| `wslDistros` | - (only `wslDistrosAsync` used; sync variant UNUSED) | 0 | 0 |
| `wslDistrosAsync` | store/tabsHelpers.ts: 1 | 1 | 2 |
| `trashEntries` | - (UNUSED by UI) | 0 | 1 |
| `trashEntriesAsync` | - (UNUSED by UI) | 0 | 0 |
| `startTrashJob` | store/actionsDelete.ts: 1 | 1 | 2 |
| `pollTrashJob` | store/actionsDelete.ts: 2 | 2 | 2 |
| `cancelTrashJob` | store/actionsCore.ts: 1 | 1 | 0 |
| `releaseTrashJob` | store/actionsDelete.ts: 1 | 1 | 2 |
| `cancelAllTrashJobs` | store/actionsCore.ts: 1 | 1 | 0 |
| `listTrash` | components/TrashView.tsx: 1 | 1 | 0 |
| `restoreTrashItems` | components/TrashView.tsx: 1 | 1 | 0 |
| `deleteTrashItems` | components/TrashView.tsx: 1 | 1 | 0 |
| `emptyTrash` | components/TrashView.tsx: 1 | 1 | 0 |
| `systemIcon` | - (UNUSED by UI) | 0 | 0 |
| `systemIconsBatch` | components/FileEntryIcon.tsx: 1 | 1 | 0 |
| `openExternal` | components/AppErrorBoundary.tsx: 1, components/CommandBar.tsx: 1, components/DetailsPane.tsx: 1, components/ReleaseNotesModal.tsx: 1, components/file-list/ArchiveHeaderBanner.tsx: 1, components/file-list/FileListContextMenus.tsx: 1, components/settings/SettingsAboutSection.tsx: 1, store/actionsArchive.ts: 1, store/actionsShell.ts: 1, store/launcher.ts: 2, store/updater.ts: 1 | 12 | 0 |
| `openWithDialog` | components/file-list/ArchiveHeaderBanner.tsx: 1, components/file-list/FileListContextMenus.tsx: 1 | 2 | 0 |
| `startExternalFileDrag` | store/dragDrop.ts: 3 | 3 | 1 |
| `openInTerminal` | store/actionsShell.ts: 1 | 1 | 0 |
| `openInVsCode` | store/actionsShell.ts: 1 | 1 | 0 |
| `resolveShortcutTarget` | store/actionsShell.ts: 1 | 1 | 0 |
| `runAsAdministrator` | store/actionsShell.ts: 1 | 1 | 0 |
| `setDesktopWallpaper` | store/actionsShell.ts: 1 | 1 | 0 |
| `revealInFileExplorer` | store/actionsShell.ts: 1 | 1 | 0 |
| `showSystemProperties` | components/PropertiesDialog.tsx: 1 | 1 | 0 |
| `pickFolder` | components/ExplorerDialogs.tsx: 1 | 1 | 0 |
| `queryShellMenu` | components/ShellContextMenu.tsx: 2 | 2 | 2 |
| `invokeShellMenuItem` | components/ShellContextMenu.tsx: 1 | 1 | 0 |
| `releaseShellMenu` | components/ShellContextMenu.tsx: 4 | 4 | 2 |
| `releaseAllShellMenus` | app/AppRuntime.ts: 1 | 1 | 0 |
| `showNativeContextMenu` | components/ShellContextMenu.tsx: 1 | 1 | 0 |
| `windowsQuickAccess` | store/prefs.ts: 1 | 1 | 0 |
| `windowsQuickAccessMtime` | - (UNUSED by UI) | 0 | 0 |
| `nameSortRanks` | format.ts: 1 | 1 | 1 |
| `systemFonts` | store/prefs.ts: 1 | 1 | 1 |
| `shellIntegrationStatus` | components/settings/SettingsGeneralSection.tsx: 1 | 1 | 0 |
| `launchArgs` | app/AppRuntime.ts: 1 | 1 | 2 |
| `captureShellSelection` | app/AppRuntime.ts: 2 | 2 | 2 |
| `setDefaultFolderHandler` | components/settings/SettingsGeneralSection.tsx: 1 | 1 | 0 |
| `setWinEHandler` | components/settings/SettingsGeneralSection.tsx: 1 | 1 | 0 |
| `osVersionLabel` | components/settings/settingsShared.tsx: 1 | 1 | 0 |
| `writeLog` | logger.ts: 1 (via `OsShell as unknown as OsShellLogApi`, optional-call) | 1 | 0 |
| `logDirPath` | logger.ts: 1 (via cast, optional-call) | 1 | 1 |
| `recentLogs` | logger.ts: 1 (via cast, optional-call) | 1 | 0 |
| `trimMemory` | app/AppRuntime.ts: 1 | 1 | 0 |

Total prod call sites: 60. Files importing `"os-shell"` (value or type imports, non-test): 30.

Importers: app/AppRuntime.ts, components/AppErrorBoundary.tsx, components/CommandBar.tsx, components/DetailsPane.tsx, components/DiskTreeView.tsx, components/ExplorerDialogs.tsx, components/FileEntryIcon.tsx, components/PropertiesDialog.tsx, components/ReleaseNotesModal.tsx, components/ShellContextMenu.tsx, components/TrashView.tsx, components/file-list/ArchiveHeaderBanner.tsx, components/file-list/FileListContextMenus.tsx, components/settings/SettingsAboutSection.tsx, components/settings/SettingsGeneralSection.tsx, components/settings/settingsShared.tsx, components/sidebar/SidebarTreeSection.tsx, components/sidebar/SidebarWslSection.tsx, format.ts, logger.ts, pathAutocomplete.ts, store/actionsArchive.ts, store/actionsCore.ts, store/actionsDelete.ts, store/actionsShell.ts, store/dragDrop.ts, store/launcher.ts, store/prefs.ts, store/tabsHelpers.ts, store/updater.ts


## 6. Porting risks
- Largest hand-written COM surface in the project; every shell extension can crash the host (hence STA thread and DLL pinning).
- Packaged (MSIX) verb discovery plus PackagedCom activation fallback is intricate.
- Recycle guard sink semantics (never permanently delete silently) must be preserved.
- OLE drag-out needs a live message pump and physical mouse state.
- Dev-host vs packaged behavior: keep the same guards.
