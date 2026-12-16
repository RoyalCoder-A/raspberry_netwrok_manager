# Card

Cards group one subject (an interface, the hotspot, a throughput reading) on `surface` with a 1px `line` border and no shadow.

- Padding `space-4`; corners `radius-xs`.
- Header row `.kl-card-head`: an overline label or `kl-card-title` (Chakra Petch, 20/24) on the left, a status badge or icon on the right.
- Metric cards show one `kl-metric` number (Chakra Petch 48px, tabular) with its unit in `<small>`, and an optional `.kl-split` footer of two mono values.
- `kl-card-featured` (2px `primary` border plus `shadow-hard`, a 4px offset shadow with no blur) marks the single most important card on a screen. Never more than one.
- Cards are not buttons by default. If the whole card is tappable, give it a trailing `chevron_right` and a pressed state of `surface-2`.
