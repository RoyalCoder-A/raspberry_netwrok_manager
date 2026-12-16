# TextField

Single-line text input with a label above, helper or error text below, and a 1px `line-strong` edge that becomes a 2px `primary` edge on focus.

- Structure: `label.kl-field` > `.kl-field-label` + `.kl-input` (holds the `<input>` and optional `kl-i sm` icons) + `.kl-help`.
- Technical values (IP, MAC, port, subnet) add `.mono` to `.kl-input` so they render in IBM Plex Mono with tabular figures.
- States: `is-focus` (or real `:focus-within`), `is-error` (2px `danger` edge plus `.kl-help.is-error` with an `error` icon), `is-disabled` (`surface-2` fill, `line` edge).
- Labels are always visible. Placeholder is a hint ("Name, IP or MAC"), never the label.
- Error text says how to fix it: "Use at least 8 characters", not "Invalid".
- Height is `control-md` (44px); radius `radius-xs`.
