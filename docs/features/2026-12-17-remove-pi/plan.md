# Remove Pi by swiping its card
**Request:** Remove PI functionality (by draging left or right the PI card on main page)
**Status:** APPROVED

## Goal
On the start screen ("Pis"), the user can swipe a saved Pi's row left or right to remove it. A confirm dialog guards against accidents. On confirm, the Pi is removed from the saved list and its BLE PIN and API token are deleted from secure storage.

## Decisions / answered questions
- Q: How to guard against accidental removal? → A: Confirm dialog ("Remove <name>?" with Cancel / Remove). Cancel, or dismissing the dialog, snaps the row back.
- Q: Delete the stored PIN and token too? → A: Yes, `PiSecrets.deleteAll(pi.id)`.
- Removal is local to the phone only. The backend has no per-phone pairing state to revoke (one shared bearer token), so there are no backend changes.

## Approach
- **Gesture:** wrap each `PiRow` in the `KeelList` with a Flutter `Dismissible` (`key: ValueKey(pi.id)`, `direction: DismissDirection.horizontal`). Both `background` and `secondaryBackground` use a `danger`-toned fill with a delete icon (`Icons.delete_sharp`), aligned to the side the swipe reveals, using Keel tokens (`KeelPalette.of(context).danger` / `onPrimary`-style contrast, `KeelSpace`, `KeelSize.iconMd`).
- **Confirm:** `confirmDismiss` opens a new `RemovePiDialog` (an `AlertDialog` styled like the existing dialogs: title "Remove <name>?", body "It will be removed from this phone along with its saved PIN and token. You can add it again later.", actions Cancel / Remove where Remove uses the danger color). It returns `true` only when the user taps Remove. A barrier tap or back press returns `false` or `null`, which counts as cancel.
- **Blocking:** while `_navigating` is set (Add Pi or Manage visit in progress), or while a removal is in flight, `confirmDismiss` returns `false` at once, so the swipe cannot race a navigation.
- **Controller:** `PiListController` gets a `PiSecrets` dependency and a `Future<void> remove(Pi pi)` method:
  1. Removes the Pi from `_pis` synchronously and notifies. `Dismissible` requires the widget to leave the tree right after `onDismissed`.
  2. Awaits `_repository.remove(pi.id)`, then `_secrets.deleteAll(pi.id)`. Each step has its own try/catch with `debugPrint` (never logs secret values).
  3. If removing from the repository fails, reloads from the repository (`load()`) so the list shows the stored truth again. A failure to delete secrets is only logged; the Pi is already gone from the list. A later re-add writes new secrets anyway.
  4. No-op after dispose.
- The running presence scan is **not** restarted (Android allows only 5 scan starts per 30 s). The removed Pi's `bleId` stays in that scan's wanted set until the scan ends. The only effect is that the scan can't end early. The next scan uses the new list.
- When the last Pi is removed, the page already shows the empty state (`!hasPis`), and the FAB hides.
- **Wiring:** `PiListPage` passes `widget.secrets`, which it already receives, into the controller. `onDismissed` calls `_controller.remove(pi)`.
- **Accessibility:** a swipe is not reachable with a screen reader, so the row also exposes a semantics custom action "Remove <name>" that runs the same confirm flow. Use `Semantics(customSemanticsActions: …)` around the row.

## Work packages
### WP1 — Swipe-to-remove on the start screen
- Owns files: `frontend/lib/features/pi_list/pi_list_controller.dart`, `frontend/lib/features/pi_list/pi_list_page.dart`, `frontend/lib/features/pi_list/remove_pi_dialog.dart` (new)
- Depends on: none
- Tasks: everything in Approach.
- Acceptance criteria:
  - [ ] AC1.1 Each saved Pi row can be swiped left and right (`DismissDirection.horizontal`). The `Dismissible` is keyed by `pi.id`, and each swipe direction shows a danger-colored background with a delete icon.
  - [ ] AC1.2 Swiping past the threshold opens `RemovePiDialog` naming the Pi. Cancel, a barrier tap or back press leaves the Pi saved and returns the row to its place.
  - [ ] AC1.3 Remove calls `PiListController.remove(pi)`. The row disappears immediately, the Pi is deleted from `PiRepository`, and `PiSecrets.deleteAll(pi.id)` is called.
  - [ ] AC1.4 A repository failure is logged and the list is reloaded from storage. A secrets failure is logged only. No secret values are logged, and no exception escapes to the UI.
  - [ ] AC1.5 A swipe while an Add Pi or Manage visit is in progress, or while another removal is in flight, does not open the dialog and does not remove anything.
  - [ ] AC1.6 Removing the last Pi shows the existing empty state, and the "Saved · N" count updates.
  - [ ] AC1.7 The running presence scan is not restarted by a removal, and `remove` is a no-op after dispose.
  - [ ] AC1.8 Screen readers get a "Remove <name>" custom semantics action that runs the same confirm-then-remove flow.
  - [ ] AC1.9 Only Keel tokens and theme are used for colors and spacing (no hard-coded colors). `flutter analyze` is clean.

## Out of scope
- Undo snackbar, bulk removal, renaming.
- Any backend or BLE change (e.g. telling the Pi to forget this phone).
- Changes to `PiRow`, `PiRepository`, `PiSecrets` or the design-system widgets (their existing APIs are enough).

## Risks / notes
- `KeelList` draws dividers between children. While a row slides away, the divider stays until the row is removed. This is acceptable.
- The `RefreshIndicator`'s vertical drag and the horizontal swipe don't conflict, because they run on different axes.
