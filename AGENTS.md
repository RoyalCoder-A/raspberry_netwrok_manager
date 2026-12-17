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
- `deploy/build-arm64.sh` (Linux arm64 build; Linux-only code compiles only there)
- `cargo run -p rpi-netmgr-server` (env: `BIND_ADDR`, default `0.0.0.0:8080`; `RUST_LOG`)

Frontend (run in `frontend/`):
- `flutter analyze`
- `flutter run`

## Conventions
- **No tests.** Don't write unit, widget, integration or any other automated tests, and don't add test-only code, `#[cfg(test)]` modules, `frontend/test/` files or test dev-dependencies. Quality is assured by the verifier (with reviewer and optimizer) reading and tracing the code, plus lint/analyze and builds.
- Keep business logic in `core`; `server` only does HTTP (extract → call core → map to response).
- Never pass user input to shell or system commands unvalidated. The server runs privileged network tooling on the Pi.
- Add dependencies to a crate with `cargo add`. Use `[workspace.dependencies]` for anything shared by more than one crate.
