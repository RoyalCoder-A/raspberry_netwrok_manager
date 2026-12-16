# Button

Buttons trigger one action; Keel buttons are square-cornered (`radius-xs`, 2px), 44px tall by default and never pill-shaped.

| Variant | Class | Use |
| --- | --- | --- |
| Primary | `kl-btn kl-btn-primary` | The one thing this screen is for. At most one per screen. |
| Secondary | `kl-btn kl-btn-secondary` | Alternatives next to a primary ("Forget network"). 1px `line-strong` border. |
| Tonal | `kl-btn kl-btn-tonal` | Frequent, low-risk actions inside cards ("Rescan"). |
| Ghost | `kl-btn kl-btn-ghost` | Inline actions and app bar text actions. |
| Danger | `kl-btn kl-btn-danger` | Destructive and disruptive actions (reboot, forget, block). Always confirm. |

- Sizes: `kl-btn-sm` (32, `control-sm`), default (44, `control-md`), `kl-btn-lg` (52, `control-lg`). Full-width bottom CTAs use `kl-btn-lg kl-btn-block` with `space-4` side margins.
- Labels: verb first, sentence case, no trailing punctuation: "Save and restart hotspot".
- Icons: Material Symbols Sharp at 20px (`kl-i sm`), leading only.
- Icon-only actions use `kl-iconbtn` (44×44) with an `aria-label`. The floating action button `kl-fab` is square with `shadow-md`.
- Focus: 2px `focus` outline, 2px offset. Disabled: 40% opacity, never a different colour.
- Consumer provides: the `<button>` element, `disabled`, `aria-label` for icon buttons.
