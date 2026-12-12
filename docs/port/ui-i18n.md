# Internationalization

## 1. Reference structure
- Files: `/home/user/velofiles-ref/locales/en.json`, `locales/zh.json`. They are NESTED JSON objects (35 top-level namespaces, e.g. `{"common": {"home": "Home"}}`); flattened with `.` the key paths are `common.home` etc. Both files have exactly 1189 leaf keys and identical key sets; every key has the same `%{name}` placeholders in en and zh.
- Placeholder syntax `%{name}` (NSH engine). No plural rules and no ICU: counts use separate keys (`...One` / `...Many`, e.g. `settings.quickAccess.syncedOne/syncedMany`, `trash.restoredOne/restoredMany`, `statusBar.countSingle/countMany`).
- Placeholder names in use (59): action, apps, branch, bytes, changed, code, cols, combo, count, current, date, depth, designer, dest, dirs, done, error, ext, files, folder, folders, format, formatted, free, from, gcode, images, index, label, limit, models, ms, n, name, page, pane, parent, path, pct, preset, query, rows, secs, shown, size, suffix, tag, target, title, to, total, tris, value, version, verts, vols.
- Some values contain apostrophes (`What's new`, `drive's`) - these matter in ICU (see conversion).
- Runtime (`src/i18n.ts`): re-exports `locale`, `setLocale`, `t` from NSH; `LanguagePreference` = `system | en | zh-CN` (PREFS.language, default system). System detection: any locale starting with `zh` (zh-CN, zh-Hans-CN, zh-SG...) resolves to zh, everything else en (test "auto-detects Simplified Chinese system locale"). Language switches live (no restart; all `t()` calls are reactive).
- Helpers to port from `src/i18n.ts`:
  - `localizedQuickAccessLabel(id)` -> `quickAccess.*`.
  - `localizedDriveLabel(name)` maps Windows labels such as "Local Disk (C:)" to localized text.
  - `localizedTagLabel(color)` -> `tags.*`; `localizedAccentLabel(id)` -> `accents.*`; `localizedDiskCategoryLabel(cat)` -> `diskTree.cat*`.
  - `localizeNativeError(msg)`: regex-maps English strings from the Rust/OS layer to `nativeErrors.*` keys (25 keys) and handles the `ARCHIVE_INVALID_PASSWORD:` / `ARCHIVE_PASSWORD_REQUIRED:` prefixes. In Zig, backend errors should be typed error codes (an enum) mapped to message keys, removing the regex.

## 2. Namespaces and key counts (en = zh)
common 60, quickAccess 7, tags 11, accents 6, kind 10, group 16, tray 14, app 6, tabs 23, addressBar 26, commandBar 37, sidebar 32, home 6, statusBar 12, fileList 74, shellMenu 9, detailsPane 15, properties 14, dialogs 29, batchRename 49, conflict 18, transfer 19, dragGhost 15, trash 35, quickLook 53, launcher 51, diskTree 98, settings 283, actions 89, git 12, releaseNotes 9, shelf 16, errorBoundary 7, toast 3, nativeErrors 25. Total 1189. (Counts by namespace sum to 1189 when including keys nested one more level, e.g. settings.about.*; counts are leaf counts.)
Release notes body text (long, per-version) lives in `src/releaseNotes.ts` with en and zh variants aligned with CHANGELOG, not in the locale files.

## 3. myzig i18n (docs/i18n.md, `src/i18n/`)
- `const L = myzig.i18n.Catalog(.{ .source = "en", .files = .{ .en = @embedFile("locales/en.json"), .zh_Hans = ... } });` Catalogs are ARB JSON per BCP-47 tag (`en.json`, `zh-Hans.json`); keys are `letter then letters/digits/_`; messages use ICU `{name}` with `plural`, `number`, `date`.
- Lookup: `L.text(.key)` (no args), `L.t(c, .key, .{ .count = n })` (reactive to the frame's locale), `L.alloc/print` variants, `.pseudo = true` for pseudo-locales in tests.
- Locale: `i18n.setLocale(i18n.matchedLanguage(langs, L.languages))` where `langs = try myzig.system.languages(gpa)`; the app owns the choice, so implement `LanguagePreference` (system/en/zh-CN) as: system -> `matchedLanguage(system langs, L.languages)`; en -> "en"; zh-CN -> "zh-Hans". Call on startup and when the pref changes (main thread); the next frame shows the new language (no restart needed).
- Compile-time key checking replaces the runtime missing-key fallback.

## 4. Conversion plan (build-time script, Zig `build.zig` step or one-off Python)
1. Flatten nested JSON; key `a.b.c` -> `a_b_c` (verified: no collisions, all valid identifiers, max length 45). Alternative camelCase gives nicer enum literals (`.settings_about_updateTitle`); prefer underscore for a lossless reverse mapping (`common_home`).
2. Placeholders `%{name}` -> `{name}`. Add `@key` metadata blocks with `placeholders` types: `count`, `n`, `rows`, `cols`, `files`, `folders`, `dirs`, `apps`, `index`, `page`, `tris`, `verts`, `models`, `images` -> `int`; `pct`, `ms`, `secs`, `bytes`, `depth`, `limit`, `value` numeric as appropriate; the rest `String`. Pre-formatted sizes/dates are passed as strings (`size`, `date`, `formatted`, `free`) using `format.zig` (port of `formatBytes` / `formatDate`) so output matches the reference exactly.
3. Escape ICU specials: a literal apostrophe must be written `''` (or quoted) in ICU MessageFormat, and literal `{`/`}` quoted with `'{'`. Keys containing `'`: `settings.about.viewReleaseNotes`, `settings.git.scanChildReposDesc`, `actions.recycleTooLargeOneDesc/ManyDesc`, `releaseNotes.title` (check myzig's exact escaping rules in docs/i18n.md "Catalogs" before generating).
4. Optionally merge `...One`/`...Many` pairs into one ICU plural message (`{count, plural, one {...} other {...}}`); zh has a single `other` form. This reduces keys by roughly the pair count; keep a mapping table if tests reference old keys. Parity-first approach: keep the pairs as-is.
5. Output `locales/en.json` and `locales/zh-Hans.json`; embed both; a unit test asserts both catalogs have identical key sets and identical placeholder sets (replaces the reference's implicit check).
6. Locale names: reference tag `zh` -> BCP-47 `zh-Hans` (Simplified), also accept `zh-CN`, `zh-SG` from system languages via `matchedLanguage`.

## 5. Behaviors to preserve
- Every user-visible string goes through the catalog, including tooltips and accessibility labels (`...A11y` keys); aria label strings are used as `ui.Tester` lookup text.
- Directory/tag/accent/quick access labels are looked up by id, never persisted translated.
- Dates: reference `formatDate` is fixed `YYYY-MM-DD HH:mm` (not locale-formatted); byte formatting is Windows-Explorer truncation, independent of locale.
- Release notes modal auto-opens once after upgrade and renders the localized body.
- Tray menu strings (`tray.*`) must be re-set on language change and on updater state change.
- Test hook: pseudo-locale or zh to verify no hardcoded English (text overflow in zh/long strings in grid cells, buttons).
