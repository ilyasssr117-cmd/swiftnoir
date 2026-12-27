# NOIR — Design Tokens

Swift (`NOIR/Theme.swift`, `Dock.swift`, `TopBar.swift`, `Glass.swift`) is
the source of truth. The Flutter extract below is historical. Where they
disagree, the Swift value wins.

## Current contract (2026-12-26)

- Dark is the designed appearance. Light is a real second palette (Settings
  → Appearance), not a stub: `N.dark` flips every token that has a light
  value. Do not ship a half-applied light theme.
- Background `#0A0A0B` (matte, not pure black). Pure black is the video
  canvas only. Signal red `#FF1E3C` is for the selected tab, focus, primary
  buttons, and the wordmark period. It is not a fill, glow, gradient, or
  selection capsule.
- Tab bar: full width, opaque `N.bg`, 49pt plus the home-indicator inset,
  hairline on top. No floating dock, no glass, no drag-to-select.
- Navigation and the search field are opaque `N.bg`. Content must not show
  through them.
- Liquid Glass stays on player controls, the toast, and over-video buttons.
- Signature: the wordmark ends in one signal-red period (`NOIR.`). That is
  the only red punctuation. It is recognisable without a logo tile, and
  deleting the period removes it.
- Type is SF Pro via `N.scaled` / `UIFontMetrics` (Dynamic Type, one curve).
  Durations and counts use tabular figures at the call site.
- Spacing unit is 4. Named steps in use: 8, 12, 16 (`Layout.margin` on
  phone), 20. Corners are continuous: field 12, artwork 16, button 16,
  grouped card 18.
- Motion: `Motion.quick` 120ms, `Motion.normal` 220ms, selection spring
  response 0.34 / damping 0.82. Reduce Motion removes the tab-bar
  animation. Haptics: selection on tab change and search-row tap, medium
  when haptics are turned on. Not on scroll.

### App icon (spec only — artwork not regenerated)

The catalog has iPhone 20/29/40/60 pt @2x and @3x plus 1024 marketing.
There is no iPad idiom and no iOS 18 dark/tinted appearance. The mark is a
red angular N on matte black. At 29pt the stroke is still one shape, not a
blur. Direction: keep a single geometric N, stroke thick enough to survive
29pt, `#0A0A0B` field, `#FF1E3C` mark, no word, no gradient, no glow.
Clear space: one stroke-width around the mark inside the icon mask.
Final art is BLOCKED on a designer export into the appiconset.

## 1. Colors

### 1.1 Palette (`Theme.swift`, enum `N`)
| Token | Dark | Light | Role |
|---|---|---|---|
| `red` | `#FF1E3C` | `#FF1E3C` | signal red (tint, active states) |
| `redDark` | `#D90429` | `#D90429` | fills carrying white text |
| `bg` | `#0A0A0B` | `#FFFFFF` | feed background (Home/Search). Swift value. The old Flutter extract `#0B0B0D` is not used. |
| `groupBg` | `#0A0A0B` | `#F2F2F7` | grouped background (Settings/Library). Same matte as `bg` in dark. |
| `surface` | `#1A1A1E` | `#FFFFFF` | grouped rows |
| `surface2` | `#2C2C2E` | `#E5E5EA` | image placeholders, inactive switch track |
| `fill` | `#1D1D1F` | `#EEEEF0` | search field, chips, segmented track |
| `line` | `#2E2E33` | `#D8D8DE` | hairlines/borders |
| `text` | `#FFFFFF` | `#000000` | primary text |
| `sub` | `#98989F` | `#6C6C70` | secondary text |
| `faint` | `#8E8E93` | `#8E8E93` | tertiary text/icons (both modes) |
| `glass` | `#141418` α0.35 (`0x59`) | `#F7F7F9` α0.60 (`0x99`) | translucent glass fill (dock, toast, top bar) |

`N.dark` is a global bool set once from effective brightness in the app
builder (`main.dart`); theme building must not mutate it (`theme.dart`).

### 1.2 ThemeData-only colors (`theme.dart`, `noirTheme`)
| Use | Dark | Light |
|---|---|---|
| scaffold / Cupertino scaffold | `#0B0B0D` | `#FFFFFF` |
| colorScheme surface | `#1C1C1E` | `#FFFFFF` |
| app-bar hairline / divider | `#38383A` | `#D1D1D6` |
| app-bar bg | bg α0.86 | bg α0.86 |
| primary / progress / switch-on | `red` | `red` |
| snackbar bg / text | `#2C2C2E` / white (unused; toast replaces it) | same |
| splash / highlight | transparent (NoSplash) | transparent |

### 1.3 Inline colors by file
| Value | Where | Use |
|---|---|---|
| white α0.18→0.0 (dark), α0.50→0.0 (light), stops 0→0.7, TL→BR | `glass.dart` | glass diagonal light gradient |
| white α0.45/0.05/0.22 (dark), α0.95/0.25/0.70 (light), stops 0/0.55/1, TL→BR | `glass.dart` `_RimPainter` | 1px specular rim |
| `line` (opaque mode) | `glass.dart` | rim when Reduce Transparency |
| black α0.45 (dark) / α0.14 (light) | `glass.dart` | glass shadow |
| black α0.40 flat / α0.55 gradient (stops 0/0.28/0.72/1) | `glass.dart` `GlassScrim` | scrim over photo/video |
| `red` α0.14 (dark) / α0.10 (light) fill; `red` α0.28/0.22 border 0.5 | `dock.dart` `_Indicator` | selected-tab capsule |
| `red` α0.14 fill, `red` glyph | `settings.dart` `_Row` | icon tile |
| `red` α0.80, width 1.2 focused / transparent 0.5 unfocused | `search_page.dart` | search field border |
| black α0.55 (`0x8C000000`) bg, white α0.15 (`0x26FFFFFF`) border 0.5 | `buttons.dart` `RoundIconButton` | over-video round button |
| `#636366` (dark) / white (light), shadow black α0.18 | `buttons.dart` `NoirSegmented` | segmented thumb |
| black α0.72 | `widgets.dart` `DurationBadge` | duration pill |
| white α0.10, width 0.5 | `widgets.dart` `VideoCard` | artwork hairline |
| black38 (α0.38) track, `red` bar | `widgets.dart` `VideoCard` | resume progress |
| `#0A0A0B` bg + `line` border, `red` glyph, `#0A0A0B` play cut | `widgets.dart` `NoirMark` | logo mark |
| black α0.35 overlay, white icon | `library.dart` active row | download thumb scrim |
| `redDark` bg, white trash 20 | `library.dart` | swipe-to-delete background |
| black (pure) | `watch.dart` | video canvas (only pure-black surface) |
| black45 (α0.45) | `watch.dart` loading | thumb dim under spinner |
| `red` / `faint` progress, `fill` track | `library.dart` | download bar |
| `red` / `faint` progress, `surface2` track | `watch.dart` | download-progress bar |

## 2. Typography (`theme.dart` unless noted)
| Style | Size | Weight | Line-height | Tracking | Color |
|---|---|---|---|---|---|
| `title` | 22 | w700 | 1.08 | −0.4 | text |
| `head` | 19 | w700 | 1.20 | −0.3 | text |
| `card` | 13.5 | w600 | 1.22 | — | text |
| `body` | 15 | w400 | 1.35 | — | sub |
| `label` | 15 | w400 | 1.25 | — | text |
| `caption` | 12 | w400 | 1.30 | — | sub |
| `overline` | 11 | w600 | 1.20 | +1.2 | red |
| nav-bar title | 22→19 (shrink) | w700 | 1.10 | −0.4 | text (`theme.dart` `_NavHeader`) |
| app-bar title | 17 | w600 | — | — | text (`theme.dart`) |
| toast | 15 | w500 | — | — | text (`theme.dart`) |
| dock label | 10.5 | w700 active / w500 | 1.10 | +0.1 | text active / faint (`dock.dart`) |
| button | 16 (compact 14.5) | w600 | — | — | per style (`buttons.dart`) |
| chip | 13.5 | w700 sel / w500 | — | — | white sel / text (`buttons.dart`) |
| segmented | 13 | w600 sel / w500 | — | — | text sel / sub (`buttons.dart`) |
| duration badge | 11 | w600 | 1.20 | tabular figures | white (`widgets.dart`) |
| wordmark | mark×0.62 | w800 | — | +3 | text + red `.` (`widgets.dart`) |
| age-gate wordmark | 34 | w800 | — | +4 | text + red `.` (`main.dart`) |
| age-gate title / body | 28 (title) / 17 (body) | w700 / w400 | 1.08 / 1.35 | −0.4 / — | text / sub (`main.dart`) |
| empty title | 20 (16 in-box) | w700 | 1.20 | −0.3 | text (`widgets.dart` `Empty`) |
| watch title | 16 | w600 | 1.30 | −0.3 | text (`watch.dart`) |
| watch action label | 11.5 | w600 | — | scale-down fit | text / sub disabled (`watch.dart`) |
| settings group header | 12 uppercase | w600 | 1.30 | +0.8 | sub (`settings.dart`) |
| settings value / cache size | 15 | w400 | — | — | sub (`settings.dart`) |
| search field / hint | 16 | w400 | — | — | text / faint (`search_page.dart`) |
| pager number | 15 | w600 | — | — | white sel / text / sub disabled (`widgets.dart`) |
| download status | 12 caption | w400 | 1.30 | tabular figures | sub; watch: text (`library.dart`, `watch.dart`) |

Dynamic Type fully respected, no global cap (`main.dart`). Swift port:
`N.title/head/card/body/label/caption/overline` and `N.scaled(size,
weight)` build fonts through `UIFontMetrics(forTextStyle: .body)`
(one curve for every style, as Dart scales all text by one factor; no
`maximumPointSize` cap), and `RootView` observes `dynamicTypeSize` so
the tree rebuilds on change. Dart line heights (title 1.08, head 1.2,
card 1.22, body 1.35, label 1.25, caption 1.3, overline 1.2) are
`N.<style>LineSpacing` = scaledSize × (height − 1), applied via
`.lineSpacing` at call sites. Icon glyphs stay fixed (Dart `Icon`);
dock label text scales inside the fixed 58pt bar. Button min-height
scales ×clamp(textScale, 1, 1.3) (`buttons.dart`); grid cell height uses
`textScaler.scale(14) × 1.25 × 2 + 2` title block (`widgets.dart`).

## 3. Radii (`theme.dart` `Radii` + inline)
| Token | Value | Use |
|---|---|---|
| `Radii.pill` | 999 | chips, duration badge |
| `Radii.dock` | 28 | floating dock (indicator = 28 − 5 padding = 23) |
| `Radii.button` | 16 | NoirButton |
| `Radii.card` | 18 | grouped lists (settings groups) |
| `N.rCard` | 14 | artwork corners |
| `N.rField` | 12 | search field |
| toast | 22 | `theme.dart` |
| segmented track / thumb | 11 / 8 | `buttons.dart` |
| watch action chip / progress card | 14 | `watch.dart` |
| settings icon tile | 8 | `settings.dart` |
| library active thumb | 8 | `library.dart` |
| pager button | 10 | `widgets.dart` |
| skeleton bar | 5 | `widgets.dart` |
| progress bar clip | 2 | `library.dart`, `watch.dart` |
| section-title bar | 2 (3×16 bar) | `widgets.dart` |
| NoirMark | size×0.26 | `widgets.dart` |
| snackbar | 14 | `theme.dart` (unused) |

## 4. Layout constants (`theme.dart` `Ctx`)
- Page margin: 16 (shortest side < 600) else 24.
- `cols` helper: 2 / 3 (shortest side < 600) — grid actually uses inner
  width: ≥900 → 4, ≥560 → 3, else 2 (`widgets.dart` `videoGridDelegate`).
- Dock bottom gap: safeBottom > 14 ? safeBottom − 4 : 10.
- Dock inset (scroll bottom padding): 58 + gap + 24.
- Grid: cross spacing 12, main spacing 18, cell = 16:9 thumb + 8 + 2 title
  lines; grid top padding 12 (`VideoGrid`) / per-caller (`SliverVideoGrid`);
  scroll cache extent 700px; bouncing physics, always scrollable.
- Hairlines: 0.5 (dividers, borders), 0.33 (app/top bar bottom).

## 5. Components

### Dock (`dock.dart`)
- Height 58 (`N.dockBar`), minimized 48; width min(screen − 40, 380);
  padding 5; radius 28; glass sigma 22 (default).
- 4 tabs: Home `house_fill`, Search `search`, Library `collections_solid`,
  Settings `gear_solid`; icon 21, active scale 1.08, gap 3, label 10.5.
- Active icon `red`, inactive `faint`; label text/faint.
- Indicator: inset 2 horizontal, radius 23, red-tinted (see §1.3).
- Drag across tabs: indicator follows finger (clamped), selection haptic on
  tab change, light haptic + select on release; tap: selection haptic.
- Minimize on scroll down (offset > 60), restore on scroll up / at top
  (`main.dart`); hidden while keyboard up; tab state preserved (IndexedStack).

### Glass (`glass.dart`)
- `GlassSurface`: radius 28 default, sigma 22 default, shadow on, blur on.
- Backdrop filter: Gaussian blur sigma, then saturation ×1.6 matrix
  (lum 0.2126/0.7152/0.0722) + brightness lift +6/255 dark, +2/255 light.
  Swift port: system Material by sigma (22/20 → `.regularMaterial`,
  18 → `.thinMaterial`, 14 → `.ultraThinMaterial`; higher sigma =
  heavier material, regular is the cap because the tint + gradient
  layer over it). No SwiftUI API saturates/brightens the backdrop by
  Dart's matrix (`.saturation()` affects content only), so Material
  vibrancy + tint + gradient approximate it; backdrop colours read
  slightly less saturated than Dart.
- Fill `N.glass` (or tint), diagonal gradient + 1px rim (see §1.3), rim
  rect deflated 0.5, radius − 0.5.
- Shadow: black α0.45/0.14, blurRadius 24, offset (0, 8); none when opaque.
- Opaque fallback (Reduce Transparency / Increase Contrast / glass off):
  solid `surface`, `line` rim, no gradient/shadow/blur. Dart keys this
  off `MediaQuery.highContrast` alone (comment: both settings surface
  there); Swift checks both settings separately — a superset trigger,
  never less opaque.
- Never nest glass (controls on a glass bar render solid).
- Sigmas used: dock 22, toast 20, nav bar 18, top bar 22, round button 14.

### Nav bar (`theme.dart` `navBar`)
- Pinned; extent safeTop + 54 → safeTop + 44; title bottom-left, margin
  horizontal, bottom padding 8; title 22→19pt.
- Bg: `bg`/`groupBg` α(0.72 + 0.2·t), blur sigma 18; bottom hairline
  `line` αt, width 0.5; opaque mode: α1, no blur.

### Top bar (`topbar.dart`, pushed pages e.g. Watch)
- Height 52 + safeTop; horizontal padding 8; back slot 52 left, title
  centered, trailing slot 52 right.
- Bg `glass` + blur sigma 22 (opaque: `bg`); bottom hairline `line` 0.33.
- Back button on glass: `fill` bg, `line` border, text glyph, no own blur.

### Buttons (`buttons.dart`)
- NoirButton: min-height 48 (compact 40) × text-scale clamp; h-padding 20
  (compact 14, tertiary 12); radius 16; border 0.5; icon 20 (compact 18);
  icon–label gap 8; spinner radius 8.
  Primary: `redDark` bg, white text. Secondary: `fill` bg, `line` border,
  text. Tertiary: transparent, `red` text.
- NoirChip: h-padding 13, pill, border 0.5; selected `redDark`/white,
  else `fill`/`line`/text. Row height 44 inside 52 container, v-padding 4,
  spacing 8 (`home.dart`).
- RoundIconButton: size 38 default (34 in watch overlay), icon 20 (17),
  hit box min 44, circle, blur sigma 14 (dark always), opaque → solid bg.
- PageBackButton: `arrow_back_ios_new_rounded` 17, label "Back".
- NoirSegmented: track `fill` radius 11 padding 3, height 32 (+6 padding);
  thumb radius 8, shadow black α0.18 blur 6 offset (0,2); no separators.

### Press / haptics (`touch.dart`, `widgets.dart` `Tap`)
- Pressable: scale 0.97 default (chip 0.93, round 0.88, search row 0.98,
  remove 0.85, settings row 1.0); down 90ms, release Motion.normal,
  easeOutCubic; haptic on release (light default, selection chip/segmented/
  settings, medium long-press); Reduce Motion disables scale.
- Tap (cards/rows): opacity 0.55 default, 0.7 cards/rows, 90ms.
- Haptics gated by Settings "Haptics" (default on): selection/light/medium/
  heavy → system equivalents.

### Cards / rows (`widgets.dart`, `library.dart`)
- VideoCard: 16:9 thumb radius 14, duration badge end/bottom 6, resume bar
  height 3 bottom, hairline white α0.1; title gap 8, 2 lines, `card` style;
  thumb decode width 400 (660 Continue Watching, 720 watch loading).
- VideoRow (Up Next): thumb width 128, badge 5/5, gap 12, title top pad 1,
  13.5/1.25, 2 lines; tap replaces watch page.
- Library row: thumb width 112 radius 14, badge 5/5, gap 12, row v-pad 6,
  trash glyph 19 sub; swipe end→start: `redDark`, trash white 20, right
  pad 22.
- Active download row: thumb 72×42 radius 8, scrim α0.35, state icon 18
  white, gap 12, title `label` 1 line, status caption tabular, gap 3,
  progress height 3 radius 2 gap 6; controls glyph 20/18, 44 hit area;
  stopping spinner radius 9 in 44×44.
- Completed row: like library row + caption "size · duration" gap 4;
  glyphs photo/share/trash 20.
- Thumb: cover fit, placeholder `surface2`, error `surface2` + play-rect
  icon 28 faint, fade-in 180ms, disk cache max width 600.

### Empty / loading / skeleton / pager (`widgets.dart`)
- Empty: icon 44 faint (28 in-box), gap 14 (6), title 20 (16), hint gap 6
  max-width 280 `body`, action gap 14 secondary button; padding h32,
  top 24/bottom dockInset (8/8 in-box).
- Loading: spinner radius 13, color `sub`.
- Skeleton: 8 cells, surface2 thumb radius 14, bars h10 radius 5 widths
  0.92/0.55, gaps 10/7; pulse opacity 0.45↔1, 900ms reverse; static under
  Reduce Motion.
- PageBar: buttons 40×40 radius 10 in 44 hit area, selected `redDark`,
  else `surface` + `line` 0.5; ‹ › arrows, … ellipsis h-pad 2; padding
  top 18, bottom dockInset; pages shown {1, page−1, page, page+1, max}.

### Home (`home.dart`)
- NavBar "Home"; pull-to-refresh (clears search cache, reloads category).
- Category chips row h52 (see chip); categories: Feet, Footjob, Femdom,
  Slave, Spit, MILF (`sources.dart` `kCategories`).
- Continue Watching (history, max 10): section title top 12 bottom 10,
  cards width 220 (260 if shortest side ≥ 600), spacing 14, h-pad margin.
- "Latest <Category>" section title top 16 bottom 10; grid; PageBar.
- Empty: triangle icon, "No Videos", "Check your connection, then try
  again.", action "Try Again". Loading: skeleton grid.
- Numbered pagination, visited pages cached exactly (no refetch/reorder),
  scroll position restored per page.

### Search (`search_page.dart`)
- NavBar "Search"; field row padding margin/8/margin/8.
- Field: height 44, `fill`, radius 12, border focused red α0.8 w1.2;
  search icon 18 faint h-pad 11; text/hint 16 "Search"; clear
  `xmark_circle_fill` 18 faint h-pad 11 (11 spacer when empty); cursor red;
  keyboard appearance follows theme; submit = search action.
- Cancel tertiary button appears when focused or text non-empty (animated
  size). Debounce 700ms, min length 3, live results as you type.
- Recent: head "Recent" + tertiary "Clear"; rows clock 18 faint, gap 12,
  v-pad 12, label style; remove × 16 faint pad 10; row padding left margin,
  right margin−10. Typed prefix suggestions max 5 (starts-with, ≠ typed).
- Hint under 3 letters: "Type at least three letters to search." caption,
  padding margin/16/margin/0.
- Empty (no recents): search icon, "Search NOIR", "Results appear as you
  type." No results: "No Results", "Try a different word or a shorter
  search.", action "Clear Search". Keyboard dismiss on drag.

### Library (`library.dart`)
- NavBar "Library" (not grouped bg); segmented Favorites/History/Downloads
  padding margin/8/margin/12.
- Empties: heart "No Favorites" / "Long-press a video, or use Favorite on
  its page."; clock "Nothing Watched Yet" / "Videos you open will show up
  here."; arrow-down-circle "No Downloads" / "Use Download on a video page."
- Active status strings: "Downloading · P% · X of Y" / "Downloading · X",
  "Paused · P% · X of Y", "Failed[ · error] · X kept"; sub-line
  "speed · N min left|s left"; notice line gap 2.
- Delete-download confirm: alert "Delete Download?", "“<title>” will be
  removed from this device. You can download it again later.", Cancel
  (default) / Delete (destructive).
- Toasts: "File missing" (above dock).

### Settings (`settings.dart`)
- Grouped bg; navBar "Settings" grouped; list padding margin/8/margin/
  dockInset. Groups bottom-pad 18; header left-pad 6 bottom 7, uppercase
  caption w600 tracking 0.8; card `surface` radius 18 border `line` 0.5;
  dividers 0.5 indent 58 `line`.
- Row: padding h14 v8; icon tile 29×29 radius 8 red α0.14, glyph 17 red;
  gap 12; title `label`, subtitle caption 1 line; value 15 sub + gap 6;
  chevron 14 faint. Press scale 1, selection haptic.
- Appearance (circle-lefthalf-fill) "Appearance" / "System, Dark or Light",
  value capitalized mode; picker System/Dark/Light.
- Playback: Autoplay (play-fill) "When a video opens", value Off/On/
  On + Next; picker Off / Play on open / Play on open + next.
  Quality (slider-horizontal-3) "Preferred stream quality", Auto/High/Low.
  Speed (speedometer) "Default playback speed", value "<speed>x",
  0.5/0.75/1/1.25/1.5/2x. Haptics (waveform) "Vibrate on taps", switch
  track red on / surface2 off; row tap toggles; turning on plays medium.
- Storage & Data: Clear Cache (trash, destructive) "Images and saved
  lists", trailing cache size 15 sub, toast "Cache cleared" above dock.
  Clear Search History (search) "Recent searches on this device", count.
  Clear Watch History (clock) "Videos you opened", count.
  Clear Favorites (heart) "Saved favorite videos", count.
  Confirms are action sheets: title "Clear search history?" etc.,
  destructive "Clear", cancel "Cancel". (Clear Cache has no confirm.)
- Footer: gap 4, Wordmark mark 28 centered, gap 6, "Version 1.0.0" caption,
  gap 40.
- Picker sheet (`widgets.dart` `showPicker`): action sheet, title, rows
  centered with 28-wide checkmark slot (checkmark 18) + 28 spacer,
  selected = default action, cancel "Cancel".

### Watch (`watch.dart`)
- TopBar with Wordmark mark 24 centered; body list bottom pad 32+safeBottom.
- Video 16:9 black canvas; loading: thumb + black45 + spinner; failed:
  in-box Empty triangle "Could not play", action "Retry".
- Title padding margin/14/margin/2, 16 w600 lh1.3 tracking −0.3.
- Action row padding margin/12/margin/0, chips height 54 radius 14 `fill`
  border `line` 0.5, padding h4 v6 (status h8), icon 19, gap 3, label 11.5
  w600 scale-down; row spacing 8. Actions: Favorite/Favorited (heart/
  heart-fill, red tint when fav), Download/Pause/Resume/Retry/Downloaded
  (red check) or status Checking (hourglass) / Stream only (lock-circle) /
  Unavailable (exclamation-circle), sub-colored, non-interactive;
  Save (photo-on-rectangle) + Share appear when downloaded.
- Toasts: "Already in Library.", "Downloading. Find it in Library."
- Download progress card: padding 14/10/6/10, radius 14 fill/line; label
  caption→text tabular + speed right gap 8; bar height 4 radius 2 gap 7,
  red downloading else faint, track surface2; trash glyph 19 red;
  stopping spinner radius 9.
- "Up Next" section top 20 bottom 12; rows padding margin/0/margin/14,
  max 30, excludes current + thumb-less.
- Overlay controls live inside video (player_controls.dart, other agent):
  quality (slider 34/17, only if >1 quality) + fullscreen (34/17) round
  buttons; controls auto-hide 3s while playing, fade 200ms; double-tap
  halves ∓10s accumulating, flash 700ms.

### Age gate / shell (`main.dart`)
- Bg `bg`, centered, max width 360, h-padding margin+8; NoirMark 84,
  gap 20, "NOIR." 34 w800 tracking 4, gap 28, "Adults only" 28,
  gap 8, "By continuing you confirm you are 18 or older." 17 body,
  gap 32, primary button "I am 18+ — Enter" expanded.
- Portrait-only browsing; status bar light/dark by theme; image cache
  160 entries / 56MB (engine-side).

### Toast (`theme.dart`)
- Capsule radius 22, sigma 20, padding h18 v12, text 15 w500 centered;
  position left/right 24, bottom safeBottom+18 or aboveDock:
  dockGap + 58 + 14; fade+rise 10pt over 220ms easeOut; auto-dismiss
  2200ms; non-interactive; replaces previous toast.

### NoirMark / Wordmark (`widgets.dart`)
- Mark default 36: `#0A0A0B` rounded square radius size×0.26, `line`
  border (width default 1); red N: stems width 0.13w, top 0.24h, bottom
  0.76h, left 0.24w, right 0.76w, diagonal; play triangle cut `#0A0A0B`
  center, width 0.16w height 0.20h, points (−0.4tw,−th/2) (−0.4tw,+th/2)
  (+0.75tw,0) from center.
- Wordmark default mark 34, gap 10, text mark×0.62 w800 tracking 3.

## 6. Motion (`theme.dart` `Motion` + inline)
| Token | Value | Curve |
|---|---|---|
| `Motion.quick` | 120ms | easeOutCubic = cubic-bezier(0.215, 0.61, 0.355, 1) |
| `Motion.normal` | 220ms | easeOutCubic |
| `Motion.fade` | 260ms | easeOutCubic |
| dock height/width | 220ms | easeOutCubic (`dock.dart`) |
| dock indicator slide | 230ms | easeOutCubic |
| dock icon scale / label | 120ms | easeOutCubic |
| segmented thumb / label | 260ms / 200ms | easeOutCubic / default |
| chip color | 220ms | easeOutCubic |
| button container | 120ms | default |
| search field border | 220ms | default |
| search clear switcher | 120ms | default |
| Cancel animated size | 220ms | easeOutCubic |
| press scale down / up | 90ms / 220ms | easeOutCubic |
| tap opacity | 90ms | default |
| thumb fade-in | 180ms | default |
| skeleton pulse | 900ms reverse | default (linear-ish) |
| toast in | 220ms | easeOut |
| watch controls fade | 200ms | default |
| seek flash | 700ms visible | — |
| controls auto-hide | 3s | — |
| search debounce | 700ms | — |
| theme switch | 0ms (one frame) | — |
Reduce Motion (`disableAnimations`) zeroes: dock, indicator, segmented,
press scale, skeleton pulse, toast, watch controls fade.

## 7. Store defaults (`store.dart`, for reference)
themeMode `dark` (dark|light|system), quality `auto` (auto|high|low),
speed 1.0, autoplay true, autoplayNext true, haptics true,
ageConfirmed false; history cap 100, searches cap 20, progress cap 300,
progress cleared ≤0.02 or ≥0.98.
