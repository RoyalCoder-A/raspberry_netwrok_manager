# TopAppBar

The top bar of every screen: 56px (`app-bar`) on `surface` with a 1px `line` bottom edge and square corners.

- Default: leading back/close `kl-iconbtn`, `kl-appbar-title` (Chakra Petch 20/24), up to two trailing icon buttons.
- `is-large`: root screens (Overview, Devices). The title drops to its own line at 32/36 (`display` style) and collapses to the default bar on scroll, gaining `shadow-sm`.
- `is-navy`: full-screen editors and modal flows (hotspot editor, onboarding). Fixed `navy-800` fill with white content in both themes, so the brand navy is always present. Pair it with a navy status bar.
- Titles are nouns ("Interfaces"), never sentences. Truncate with an ellipsis, never wrap (except `is-large`).
