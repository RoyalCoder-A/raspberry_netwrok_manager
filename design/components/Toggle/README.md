# Toggle

Binary and small-choice controls: a square switch, a square checkbox and a segmented control, all with 1–2px corners.

- Switch `kl-switch` (`role="switch"`, `aria-checked`): 48×28 track, square 20px thumb. Off: `surface-2` track, `line-strong` edge and thumb. On: `primary` track, `on-primary` thumb. Takes effect immediately; use it for settings, not for form submits.
- Checkbox `kl-check`: 20px square, 2px `line-strong` edge; checked fills `primary` with a `check` glyph. For multi-select lists and consent.
- Segmented control `kl-seg`: 2–3 mutually exclusive options (band, filter). Track `surface-2`; selected segment fills `primary` with `on-primary` text. Use `is-block` for full width. Each segment is a `<button aria-pressed>`.
- Motion: 120ms `ease-sharp`, removed under Reduce Motion.
