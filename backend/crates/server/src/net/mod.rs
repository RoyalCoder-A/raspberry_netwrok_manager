//! Network-stack adapters that implement [`WifiBackend`] and [`VpnBackend`].
//!
//! On Linux the server drives NetworkManager ([`nm::NmBackend`]) and systemd
//! ([`systemd::SystemdBackend`]) over the system D-Bus. Other platforms get
//! [`UnavailableBackend`] and [`UnavailableVpnBackend`], so the server still
//! builds and runs for development.

pub mod nm;
pub mod systemd;

use std::path::Path;
use std::sync::Arc;
use std::time::Duration;

use rpi_netmgr_core::{
    Error, Result,
    vpn::{UnitState, VpnBackend},
    wifi::{
        BoxFuture, ConnRef, ConnectErrorCode, ConnectFailure, ConnectRequest, Connected, Interface,
        WifiBackend, WifiNetwork,
    },
};

/// The VPN (process manager) backend for this platform.
pub fn vpn_backend() -> Arc<dyn VpnBackend> {
    #[cfg(target_os = "linux")]
    {
        Arc::new(systemd::SystemdBackend::new())
    }
    #[cfg(not(target_os = "linux"))]
    {
        Arc::new(UnavailableVpnBackend)
    }
}

/// A VPN backend for platforms without systemd. Nothing ever runs: `start`
/// fails with [`Error::Unavailable`], `stop` succeeds, every unit is
/// inactive and `openvpn` counts as not installed, so configs can still be
/// uploaded, listed and deleted for development.
#[derive(Debug, Clone, Copy, Default)]
#[cfg_attr(target_os = "linux", allow(dead_code))]
pub struct UnavailableVpnBackend;

impl VpnBackend for UnavailableVpnBackend {
    fn start<'a>(&'a self, _unit: &'a str, _conf_path: &'a Path) -> BoxFuture<'a, Result<()>> {
        Box::pin(async {
            Err(Error::Unavailable(
                "systemd is only supported on Linux".into(),
            ))
        })
    }

    fn stop<'a>(&'a self, _unit: &'a str) -> BoxFuture<'a, Result<()>> {
        Box::pin(async { Ok(()) })
    }

    fn unit_state<'a>(&'a self, _unit: &'a str) -> BoxFuture<'a, Result<UnitState>> {
        Box::pin(async { Ok(UnitState::Inactive) })
    }

    fn openvpn_installed(&self) -> bool {
        false
    }
}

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
