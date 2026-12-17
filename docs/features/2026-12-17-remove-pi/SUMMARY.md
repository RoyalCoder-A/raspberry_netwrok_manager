# Remove Pi by swiping its card
**Date:** 2026-12-17 · **Rounds:** 2 · **Status:** Done

## What
On the start screen ("Pis"), swipe a saved Pi's row left or right to remove it. A "Remove <name>?" dialog asks for confirmation; Cancel (or tapping outside / back) snaps the row back. On Remove, the Pi disappears from the list and storage, and its saved BLE PIN and API token are deleted from secure storage. Screen-reader users get a "Remove <name>" action on each row that runs the same flow.

## How
- `Dismissible` per row (keyed by `pi.id`, horizontal), danger background with delete icon on both sides; row wrapped in a `surface` `ColoredBox` so the danger fill only shows on the swiped side — `pi_list_page.dart`
- `confirmDismiss` → `RemovePiDialog`; only an explicit Remove returns true — `remove_pi_dialog.dart`
- `PiListController.remove(pi)`: drops the Pi from the list synchronously (Dismissible requirement), then `PiRepository.remove`, then `PiSecrets.deleteAll`. Repo failure → log + reload from storage (secrets kept); secrets failure → log only. Never throws, no-op after dispose, does not restart the presence scan — `pi_list_controller.dart`
- `_removing` guard: blocks a second removal and Add Pi / Manage while a removal is in flight (and swipes are blocked during a visit), so no reload can resurrect a Pi mid-delete — `pi_list_page.dart`
- `Semantics(container: true, customSemanticsActions: …)` per row for accessibility

## Changed files
- `frontend/lib/features/pi_list/pi_list_controller.dart` — `PiSecrets` dependency, `remove(Pi)`
- `frontend/lib/features/pi_list/pi_list_page.dart` — swipe, confirm, guards, semantics action, remove background
- `frontend/lib/features/pi_list/remove_pi_dialog.dart` (new) — confirm dialog

## How to use / test
- `cd frontend && flutter analyze` (clean) and `flutter run`
- With ≥1 saved Pi: swipe a row left or right → dialog → Cancel keeps it, Remove deletes it; removing the last Pi shows the empty state.

## Notes
- Local-only removal; the backend has no per-phone state to revoke.
- If secure-storage deletion fails, the old PIN/token stay orphaned under the removed id (never read again; re-add gets a new id). Only the failure is logged.
- The running presence scan keeps the removed Pi's BLE id until it ends (max 15 s), so it can't finish early; intentional, to stay under Android's scan-start limit.
- Not tested on a device (incl. TalkBack/VoiceOver); verified by code tracing and `flutter analyze`.
