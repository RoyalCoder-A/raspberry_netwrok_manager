//! Domain logic for the Raspberry Pi network manager.
//!
//! This crate has no HTTP or framework dependencies, so it can be tested and
//! reused on its own (for example by a future CLI).

pub mod device_name;
pub mod discovery;
pub mod free;
mod fsutil;
pub mod hotspot;
pub mod pin;
pub mod reset;
pub mod routing;
pub mod token;
pub mod vpn;
pub mod wifi;

use serde::Serialize;

/// Errors produced by the domain layer.
#[derive(Debug, Clone, thiserror::Error)]
pub enum Error {
    #[error("not found: {0}")]
    NotFound(String),
    #[error("invalid input: {0}")]
    InvalidInput(String),
    #[error("system command failed: {0}")]
    Command(String),
    /// The resource is busy (e.g. a connect is already running) → HTTP 409.
    #[error("busy: {0}")]
    Busy(String),
    /// The request conflicts with the current state (e.g. freeing an
    /// interface while no other interface is connected) → HTTP 409.
    #[error("conflict: {0}")]
    Conflict(String),
    /// A required system service (e.g. NetworkManager) isn't reachable → 503.
    #[error("unavailable: {0}")]
    Unavailable(String),
    /// Missing or wrong credentials → HTTP 401.
    #[error("unauthorized")]
    Unauthorized,
}

pub type Result<T> = std::result::Result<T, Error>;

/// Basic service info, returned by the health endpoint.
#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
pub struct ServiceInfo {
    pub name: &'static str,
    pub version: &'static str,
}

impl ServiceInfo {
    pub const fn current() -> Self {
        Self {
            name: "rpi-netmgr",
            version: env!("CARGO_PKG_VERSION"),
        }
    }
}
