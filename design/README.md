# Keel

> Folder layout: `tokens/` (keel-tokens.css, keel-tokens.json, tokens.source.json), `fonts/` (WOFF2 + fonts.css), `components/keel-components.css` plus one folder per component with guidelines (README.md) and a standalone preview.html you can open in a browser. Live reference: https://claude.ai/artifact/94DE85LgWAk7dYgiHdj12x

Keel is the design system for a mobile network manager: sharp edges, deep navy, and type built for reading numbers, addresses and states at a glance. "Keel" is a working name; rename it freely.

## Principles

1. **Sharp, not harsh.** Corners are 0 or 2px (`radius-none`, `radius-xs`). The largest radius is 4px (`radius-sm`) on sheets. Only status dots are round. No pills.
2. **Navy carries the brand.** `primary` is navy `#12285a` in light; in dark the surfaces become navy-black (`bg #060b16`, `surface #0c1424`) and `primary` lifts to `#8db0f2` so actions stay legible.
3. **Lines before shadows.** Separate with 1px `line` hairlines. Only things that float (menus, sheets, FAB) get `shadow-md`/`shadow-lg`. One featured card per screen gets the signature `shadow-hard`: a 4px offset with no blur.
4. **Data is mono.** IPs, MACs, ports, speeds and counts use IBM Plex Mono or Chakra Petch with tabular figures so columns line up.
5. **Status has four colours and four meanings.** `success`, `warning`, `danger`, `signal`. They are never decorative.

## Typography

Three free Google Fonts families (SIL Open Font License), included as WOFF2 files under `fonts/` (load them with `fonts/fonts.css`):

| Role | Family | Why |
| --- | --- | --- |
| Display (`--font-display`) | **Chakra Petch** 500/600 | The "sharp font". Its letters have chamfered, cut-off corners instead of curves, so headings and big numbers feel machined and technical, echoing the square UI. Used only at 20px and up, where its character shows and readability holds. |
| Text (`--font-sans`) | **IBM Plex Sans** (variable) | Crisp, slightly squared grotesque with angled terminals; pairs with Chakra Petch without competing, and stays very readable at 13–17px on phones. |
| Data (`--font-mono`) | **IBM Plex Mono** 400/500 | Same skeleton as Plex Sans, so mono values sit naturally inside sentences. Clear 0/O and 1/l for addresses. |

Scale (mobile, px): `metric` 48/48 · `display` 32/36 · `headline` 24/28 · `title` 20/24 in Chakra Petch; `title-sm` 17/22 · `body-lg` 17/24 · `body` 15/22 · `body-sm` 13/18 · `label` 14/16 · `overline` 11/14 uppercase in Plex Sans; `data` 15/20 · `data-sm` 12/16 in Plex Mono. Minimum text size is 11px, and only for uppercase overlines and badges.

## Colour

Semantic tokens switch between Light and Dark; the raw `navy-50…950` scale is fixed and meant for charts, illustration and the always-navy app bar (`navy-800`).

- Text: `ink` on `bg`, `surface`, `surface-2`; secondary text is `ink-muted` (4.5:1+ on all three in both themes).
- Actions: `primary` fill with `on-primary` text; tonal actions `primary-soft` with `on-primary-soft`.
- Control edges use `line-strong` (3:1+); decorative dividers use `line`.
- Focus is a 2px `focus` outline with a 2px offset on every interactive element.
- Status pairs: `success`/`success-soft`, `warning`/`warning-soft`, `danger`/`danger-soft`, `signal`/`signal-soft`. Strong colour is text-safe on its soft fill in both themes.

## Spacing, size and layout

4px grid: `space-1` 4 through `space-16` 64. Screen side margins and card padding are `space-4` (16). Sections are separated by `space-6` (24). Touch targets are at least 44px (`control-md`); bars are `app-bar` 56 and `tab-bar` 64; list rows are at least `list-row` 56.

## Elevation

`shadow-none` (default) → `shadow-sm` (sticky app bar) → `shadow-md` (menus, snackbars, FAB) → `shadow-lg` (sheets, dialogs, over `scrim`). `shadow-hard` is the brand accent, for one featured card per screen. In dark, shadows add a faint navy edge so raised surfaces still separate from the ground.

## Iconography

Use **Material Symbols Sharp** (Google, Apache 2.0): the "Sharp" style has square corners and terminals that match Keel. Settings: weight 400, grade 0, optical size 24 (20 inside buttons and fields), fill 0; fill 1 only for the active tab. Size 24px (`icon-md`) or 20px (`icon-sm`). Useful names: `wifi`, `wifi_off`, `wifi_tethering`, `lan`, `router`, `vpn_lock`, `devices`, `dns`, `speed`, `refresh`, `power_settings_new`.

## Motion

120ms for presses and toggles, 200ms for sheets and tab changes, easing `cubic-bezier(0.2, 0, 0, 1)` (fast out, hard stop). No bounce or overshoot. Honour Reduce Motion by removing transitions.

## Voice

Short, technical, calm. State the fact, then the fix: "Handshake failed. Check the peer's public key." Use exact units (Mb/s, dBm, GHz) and show raw values in mono.

## Components

Button, TextField, Card, TopAppBar, TabBar, ListItem, Toggle (switch, checkbox, segmented control) and StatusIndicator (dot, badge, signal bars, notice), plus a Screens page with three phone mockups (Overview light, Devices dark, Hotspot editor light). The previews are plain HTML using the `kl-` classes in `components/keel-components.css`, which reads only token custom properties; port them to your framework of choice.

## Exporting tokens

`tokens/` holds ready-to-use files generated from `tokens.source.json`:

- `tokens/keel-tokens.css`: CSS custom properties, light on `:root`, dark on `[data-theme="dark"]` and under `prefers-color-scheme: dark`, plus one class per text style.
- `tokens/keel-tokens.json`: a flat JSON (colours per theme, type styles with numeric px, space, radius, shadow, sizes, motion) that maps directly onto React Native `StyleSheet`, Flutter `ThemeData`, SwiftUI or Compose constants.
