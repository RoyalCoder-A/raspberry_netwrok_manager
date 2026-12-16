# ListItem

List rows are the workhorse of Keel: one interface, device, network or setting per row, at least 56px tall (`list-row`).

- Anatomy: optional leading 40×40 tile (`kl-row-lead`, `surface-2`, `radius-xs`) with a 24px icon and an optional status dot at its corner; title (`body-lg`); optional subtitle (`body-sm`, or `data-sm` mono with `.kl-mono` for IP/MAC); trailing value, chevron, badge, signal bars or a switch.
- Groups: `kl-list` is full-bleed with top and bottom hairlines; `kl-list is-inset` sits inside `space-4` margins with a 1px border, for settings.
- Section label above each group: `kl-overline` (11px, uppercase, 1.2px tracking, `ink-muted`).
- Dividers are 1px `line`, inset to the text column (68px) when rows have a leading tile; add `no-lead` for full-inset rows.
- States: `is-selected` (`primary-soft` fill, leading tile turns `primary`), `is-pressed` (`surface-2`).
- One trailing element per row. A row with a switch toggles on row tap too.
