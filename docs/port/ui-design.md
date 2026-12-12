# Design tokens, typography, motion, icons

Sources: `/home/user/velofiles-ref/nsh.json` (cssVars light/dark), `src/ui/themes.ts`, `src/ui/Icon.tsx`, `src/ui/motion.ts`, `DESIGN.md`. Direction: Windows 11 "Files"-style calm Fluent neutrals, hairline borders, restrained accent.

## 1. How to map onto myzig

myzig `ui.Theme` (docs/ui/styling.md "The theme") has fixed fields: `dark, background, surface, surface_hover, text, muted, border, accent, accent_hover, accent_text, ring, track, knob, danger, success, warning, shadow, font, mono_font, tooltip_delay`. Build two `ui.Theme` values (light, dark) plus presets, and keep the extra semantic tokens (folder, code, media, archive, git-*, disktree palettes, tag colors) in an app-level `Tokens` struct looked up by `theme.dark`. Switching: `ui.themes.apply(c, theme)` first in the view (docs/ui/styling.md "Named themes", "Switching themes, animated"); system appearance via `myzig.isDark()`; accent via the user pref (do not use `myzig.accentColor()`).

Mapping table (VeloFiles CSS var -> `ui.Theme` field or app token):

| VeloFiles var | light | dark | myzig |
|---|---|---|---|
| background | #f3f3f3 | #1c1c1c | `background` |
| foreground | #1b1b1b | #f3f3f3 | `text` |
| card | #ffffff | #232323 | `surface` (cards, inputs, settings canvas) |
| popover | #fcfcfc | #2b2b2b | token `popover` (menus, dialogs) |
| primary | #0067c0 | #60cdff | `accent` (overridden by accent pref) |
| primary-foreground | (white-ish per accent) | (dark per accent) | `accent_text` |
| muted | #e8e8e8 | #2d2d2d | `surface_hover` / hover washes |
| muted-foreground | #5d5d5d | #a1a1a1 | `muted` |
| accent (selection bg) | #e3eef9 | #283a4a | token `selection` (per accent) |
| destructive | #c42b1c | #ff6b6b | `danger` |
| border | #e0e0e0 | #333333 | `border` |
| input | #d6d6d6 | #3d3d3d | token `input_border` |
| ring | = primary | = primary | `ring` |
| sidebar tokens | derived from background / accent | | token `sidebar_bg`, `sidebar_accent`, `sidebar_border`, `sidebar_primary(+fg)`, `sidebar_ring` |
| folder | #d99416 | #f5be4f | token (folder icon tone) |
| code | #2563eb | #60a5fa | token |
| media | #0d9488 | #2dd4bf | token |
| archive | #c2410c | #fb923c | token |
| success | #0f7b0f | #6ccb5f | `success` |
| warning | #9d5d00 | #fce100 | `warning` |
| git-clean | #10893e | #2da44e | token |
| git-modified | #d9383a | #ef5350 | token |
| git-added | #0f766e | #14b8a6 | token |
| git-untracked | #0078d4 | #3898ff | token |
| git-conflict | #d97706 | #f59e0b | token |
| git-ignored | #8a8a8a | #6e6e6e | token |
| git-badge-fg | #ffffff | #ffffff | token |

Radius: `--radius` 0.375rem = 6 pt for controls, `radius-lg` 8 pt for cards/menus/dialogs, round pills (`rounded-full`) for the omnibar, scope pill, search box, update pill, new-tab button. Tab top corners rounded-lg.

## 2. Theme presets (PREFS.theme)
- `system`: follows OS (light or dark tokens above).
- `light`, `dark`: tokens above.
- `dark-gray`: dark tokens with the DARK_GRAY_SURFACE overrides: background #26282c, foreground #f0f2f5, card #2f3237, popover #383c42, secondary #3b3f46, muted #363a40, muted-foreground #adb3bc, border #434850, input #4d525b, sidebar #26282c, sidebar-accent #373b42, sidebar-border #3e424a.

## 3. Accents (PREFS.accent; labels via `accents.*`)
Accent overrides: primary, primary-foreground, accent (selection bg), ring, sidebar-primary (+foreground), sidebar-ring.

| id | light primary / selection | dark primary / selection | primary-foreground (dark) |
|---|---|---|---|
| blue (default) | #0067c0 / #e3eef9 | #60cdff / #283a4a | existing |
| purple | #6d28d9 / #ede9fe | #a78bfa / #352c4a | #0f0a1a |
| green | #15803d / #dcfce7 | #4ade80 / #1f3b2c | #052e16 |
| orange | #c2410c / #ffedd5 | #fb923c / #452e20 | #1c0d04 |
| rose | #be123c / #ffe4e6 | #fb7185 / #45262e | #1f080d |
| slate | #334155 / #e2e8f0 | #cbd5e1 / #363e49 | #0f172a |
(Light primary-foreground is white.) Use `theme.accentInk()` (styling.md "Palettes") for accent-colored text/icons.

## 4. Tag colors (6; `tags.*`)
red #ef4444, orange #f97316, yellow #eab308, green #22c55e, blue #3b82f6, purple #a855f7 (`src/store/tags.ts` TAG_COLORS; same in light and dark). Rendered as 8 px dots (`TagDots`), 10 px in menus.

## 5. DiskTree visualization palettes
Item slots (10), light: #2563eb #0d9488 #4f46e5 #d97706 #e11d48 #0891b2 #7c3aed #059669 #ea580c #db2777; other #64748b.
Item slots, dark: #3b82f6 #14b8a6 #6366f1 #f59e0b #f43f5e #06b6d4 #8b5cf6 #10b981 #f97316 #ec4899; other #94a3b8.
Age buckets (recent <7d, month <30d, quarter <6m, year <1y, old 1-3y, ancient >3y): light #10b981 #06b6d4 #3b82f6 #f59e0b #ea580c #e11d48; dark #34d399 #22d3ee #60a5fa #fbbf24 #fb923c #fb7185.
Categories light: folder #3b82f6, media #0d9488, code #6366f1, archive #ea580c, document #ca8a04, app #db2777, other #64748b. Dark: folder #60a5fa, media #2dd4bf, code #818cf8, archive #fb923c, document #eab308, app #f472b6, other #94a3b8.
3D viewport clear colors: light CSS #f4f5f8, rgb(0.955, 0.962, 0.975); dark #25272d, rgb(0.145, 0.155, 0.175).

## 6. Typography
- Bundled font: Noto Sans SC Variable (`assets/fonts/NotoSansSC-Variable.ttf`, weights 100-900) - embed with `@embedFile` and register via myzig fonts (`src/ui/fonts.zig`, docs/ui/text.md). Font family pref: `bundled` (default), `system`, or `custom` (custom family with the bundled font as CJK fallback). Mono font for hashes/code.
- Base size 14 (min 12, max 18, presets 12, 13, 14, 15, 16, 18). Text sizes: xs 12, sm 14, base 16, lg 18, xl 20, 2xl 24, plus literal 11 and 13 px. Scaling: delta = fontSize - 14; size = max(10, base + delta); line height = max(size + 3, base_lineheight + round(delta * 1.35)). Row heights and icon sizes do not scale (only text).
- Weights used: regular, medium (labels, nav items), semibold (headings, group labels).
- Language fallback: Latin + CJK from the same bundled font so en/zh render identically.

## 7. Spacing and metrics (points)
- Title bar/tab strip 40; tab h 32 (min w 96, max 196, gap 4); address bar 44 (omnibar 32); command bar 36; dual-pane header 36; status bar 28; sidebar footer 32; sidebar width default from PREFS (196..340); details pane 220..380; settings header 48, nav width 208, content max 740 (padding 32/24); details row 28 (compact 24); column header 28; grid cell metrics per size (see ui-screens.md 5.2); popup rows 28; controls 28-32; icons 14-16 (file icon 15, compact 14; sidebar quick grid 18; grid icons 32/48/72/104); settings nav icons 14.
- Gaps: toolbars 4; settings cards gap 20; grid padding 12/8, gap 8/6.
- Selection/hover: hover = `muted/70` wash; selected row = selection bg (`accent` var); focus ring 2 px ring color; drop hover = primary border + primary 15% fill; drag/cut opacity 45%.
- Scrollbars: thin overlay (myzig `src/ui/scrollbar.zig`).

## 8. Motion tokens
- Durations: instant 120 ms, fast 180 ms, base 240 ms, slow 360 ms.
- Button press: scale 0.97 (icon button 0.95, 150 ms). Hover wash: color transition fast.
- Popup surface: enter `opacity 0, scale 0.95, translateY -4` to rest over 100 ms; exit `opacity 0, scale 0.95`. Surface style: min width 176, rounded, 1 px border, popover bg, padding 4, shadow-lg.
- Layout animation: details pane open/close 240 ms; shelf 200 ms; tab strip scroll animated unless reduce-motion.
- Reduce motion: pref/OS honored (`motion.reduced(c)`, docs/ui/motion.md "Less motion"): values jump, fades remain.
- myzig: `motion.Animation{ .duration = 0.12..0.36 }` curves (docs/ui/motion.md "Animations", "Transitions"); overlay enter/exit via transitions.

## 9. Icons (Lucide set, 24 grid, stroke 2 scaled)
Names used by `Icon` (`src/ui/Icon.tsx`): arrow-left, arrow-left-right, arrow-right, arrow-up, arrow-up-down, refresh-cw, chevron-left, chevron-right, chevron-down, chevron-up, home, hard-drive, monitor, download, file-text, image, music, film, plus, folder-plus, file-plus, scissors, copy, clipboard-paste, pencil, trash-2, search, x, check, more-horizontal, external-link, eye, eye-off, list, layout-grid, columns-2, columns-3, panel-left, panel-right, sun, moon, contrast, folder, file, file-code, file-braces, file-cog, file-lock, file-terminal, file-spreadsheet, file-diff, file-type, file-image, file-audio, file-video, file-archive, book-open, database, git-branch, grip-vertical, minus, terminal, info, alert-circle, pin, pin-off, settings, zap, calculator, shield, command, corner-down-left, app-window, folder-open, folder-input, folder-symlink, inbox, link-2, keyboard, star, undo-2, redo-2, play, pause, volume-2, volume-x, repeat, rotate-ccw, rotate-cw, tag, chart-pie, circle-arrow-up, cloud, cloud-download, loader-circle, lock, linux (custom tux SVG).
- Tones: default, muted, primary, primary-foreground, destructive, folder, code, media, archive, success, warning.
- File icon selection: `fileIconForEntry` in `src/format.ts` (by extension/kind: code -> file-code, json -> file-braces, config -> file-cog, secrets -> file-lock, shell -> file-terminal, spreadsheets -> file-spreadsheet, images -> file-image, audio -> file-audio, video -> file-video, archives -> file-archive, docs -> file-text/book-open, default file; folders folder with `folder` tone); `quickAccessIcon(id)` for sidebar shortcuts (desktop monitor, downloads download, documents file-text, pictures image, music music, videos film).
- Icon style pref: `lucide` (these) or `system` (Windows shell icons) - see ui-screens.md section 25.
- myzig mapping: `src/ui/lucide/` ships Lucide SVGs and `src/ui/lucide.zig`/`icons.zig` look them up by name (docs/ui/rendering.md; all names above exist in `src/ui/lucide/icons/` except: `more-horizontal` -> use `ellipsis`, `alert-circle` -> use `circle-alert` (newer Lucide names); `linux` (custom tux) needs a custom SVG via `src/ui/svg*.zig`. Add a comptime table check for the rest.

## 10. Backdrop
Pref `windowBackdrop`: none/solid, mica, mica-alt. With backdrop active surfaces use alpha (background 65%, card 90%, sidebar 45%). myzig: `src/ui/backdrop.zig`; check window options in `src/window_types.zig`.
