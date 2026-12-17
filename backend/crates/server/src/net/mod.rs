//! Network-stack adapters that implement [`WifiBackend`].
//!
//! On Linux the server drives NetworkManager over the system D-Bus
//! ([`nm::NmBackend`]). Other platforms get [`UnavailableBackend`], which
//! answers every call with [`Error::Unavailable`] (HTTP 503), so the server
//! still builds and runs for development.

pub mod nm;

use std::sync::Arc;
use std::time::Duration;

use rpi_netmgr_core::{
    Error, Result,
    wifi::{
        BoxFuture, ConnRef, ConnectErrorCode, ConnectFailure, ConnectRequest, Connected, Interface,
        WifiBackend, WifiNetwork,
    },
};

/// The Wi-Fi backend for this platform.
pub fn backend() -> Arc<dyn WifiBackend> {
    #[cfg(target_os = "linux")]
    {
        Arc::new(nm::NmBackend::new())
    }
    #[cfg(not(target_os = "linux"))]
    {
        Arc::new(UnavailableBackend)
    }
}

/// A backend for platforms without NetworkManager: every call fails with
/// [`Error::Unavailable`] and every connect with [`ConnectErrorCode::Failed`].
#[derive(Debug, Clone, Copy, Default)]
#[cfg_attr(target_os = "linux", allow(dead_code))]
pub struct UnavailableBackend;

#[cfg_attr(target_os = "linux", allow(dead_code))]
const UNAVAILABLE: &str = "NetworkManager is only supported on Linux";

impl WifiBackend for UnavailableBackend {
    fn interfaces(&self) -> BoxFuture<'_, Result<Vec<Interface>>> {
        Box::pin(async { Err(Error::Unavailable(UNAVAILABLE.into())) })
    }

    fn scan<'a>(&'a self, _iface: &'a str) -> BoxFuture<'a, Result<Vec<WifiNetwork>>> {
        Box::pin(async { Err(Error::Unavailable(UNAVAILABLE.into())) })
    }

    fn active_connection<'a>(&'a self, _iface: &'a str) -> BoxFuture<'a, Result<Option<ConnRef>>> {
        Box::pin(async { Err(Error::Unavailable(UNAVAILABLE.into())) })
    }

    fn connect<'a>(
        &'a self,
        _iface: &'a str,
        _req: &'a ConnectRequest,
        _timeout: Duration,
    ) -> BoxFuture<'a, std::result::Result<Connected, ConnectFailure>> {
        Box::pin(async { Err(ConnectFailure::new(ConnectErrorCode::Failed)) })
    }

    fn activate<'a>(&'a self, _iface: &'a str, _conn: &'a ConnRef) -> BoxFuture<'a, Result<()>> {
        Box::pin(async { Err(Error::Unavailable(UNAVAILABLE.into())) })
    }

    fn delete<'a>(&'a self, _conn: &'a ConnRef) -> BoxFuture<'a, Result<()>> {
        Box::pin(async { Err(Error::Unavailable(UNAVAILABLE.into())) })
    }

    fn set_autoconnect<'a>(&'a self, _iface: &'a str, _enabled: bool) -> BoxFuture<'a, Result<()>> {
        Box::pin(async { Err(Error::Unavailable(UNAVAILABLE.into())) })
    }

    fn disconnect<'a>(&'a self, _iface: &'a str) -> BoxFuture<'a, Result<()>> {
        Box::pin(async { Err(Error::Unavailable(UNAVAILABLE.into())) })
    }
}
