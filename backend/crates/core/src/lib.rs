//! Domain logic for the Raspberry Pi network manager.
//!
//! This crate has no HTTP or framework dependencies, so it can be tested and
//! reused on its own (for example by a future CLI).

pub mod device_name;
pub mod discovery;
pub mod pin;

use serde::Serialize;

/// Errors produced by the domain layer.
#[derive(Debug, thiserror::Error)]
pub enum Error {
    #[error("not found: {0}")]
    NotFound(String),
    #[error("invalid input: {0}")]
    InvalidInput(String),
    #[error("system command failed: {0}")]
    Command(String),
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn service_info_has_version() {
        assert!(!ServiceInfo::current().version.is_empty());
    }
}
