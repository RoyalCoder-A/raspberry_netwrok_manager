# StatusIndicator

Status is the core of a network app, so Keel gives it four fixed meanings and never uses those colours for anything else: `success` online/healthy, `warning` degraded/weak, `danger` offline/error/blocked, `signal` live activity or info.

- Dot `kl-dot` (8px circle, the only round shape in Keel besides avatars): beside text in `kl-status`, or on the corner of a list row's leading tile.
- Badge `kl-badge`: 22px, 11px uppercase, `radius-xs`, soft fill with the strong colour as text (`success`, `warning`, `danger`, `signal`), neutral, or `primary` for "New".
- Signal bars `kl-bars` with `data-level="0–4"`: filled bars use `ink`; add `is-weak` at level 1 to turn the bar `warning`.
- Notice `kl-notice`: a full-width soft banner with an icon, bold title and `ink` body. Not a left-border card.
- Never rely on colour alone: every dot or badge sits beside a word ("Online", "Weak"), and the four colours differ in lightness as well as hue.
