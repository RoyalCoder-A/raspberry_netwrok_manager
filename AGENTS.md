# Raspberry Pi Network Manager

Monorepo with a mobile app and the backend that runs on the Raspberry Pi.

## Layout
- `frontend/` — Flutter app (Android + iOS). Package `raspberry_network_manager`, org `com.rpinetmgr`.
- `backend/` — Rust Cargo workspace (edition 2024).
  - `crates/core` (`rpi-netmgr-core`) — domain logic, no HTTP deps. Errors: `rpi_netmgr_core::Error`.
  - `crates/server` (`rpi-netmgr-server`) — axum HTTP server. Routes live in `routes.rs` under `/api/v1`, shared state in `state.rs`, HTTP error mapping in `error.rs`, env config in `config.rs`.
- `docs/features/` — artifacts produced by the `/feature` workflow.

## Commands
Backend (run in `backend/`):
- `cargo fmt --check && cargo clippy --all-targets -- -D warnings`
- `cargo test`
- `cargo run -p rpi-netmgr-server` (env: `BIND_ADDR`, default `0.0.0.0:8080`; `RUST_LOG`)

Frontend (run in `frontend/`):
- `flutter analyze`
- `flutter test`
- `flutter run`

## Conventions
- Keep business logic in `core`; `server` only does HTTP (extract → call core → map to response).
- Never pass user input to shell or system commands unvalidated. The server runs privileged network tooling on the Pi.
- Add dependencies to a crate with `cargo add`. Use `[workspace.dependencies]` for anything shared by more than one crate.
