//! Network-stack adapters that implement [`WifiBackend`], [`VpnBackend`],
//! [`HotspotBackend`] and [`RoutingBackend`].
//!
//! On Linux the server drives NetworkManager ([`nm::NmBackend`]), systemd
//! ([`systemd::SystemdBackend`]), for hotspots both plus wpa_supplicant
//! ([`hotspot::NmHotspotBackend`]) over the system D-Bus, and for policy
//! routes systemd oneshot units (`routing::SystemdRouting`). Other platforms
//! get [`UnavailableBackend`], [`UnavailableVpnBackend`],
//! [`UnavailableHotspotBackend`] and [`UnavailableRoutingBackend`], so the
//! server still builds and runs for development.

pub mod hotspot;
pub mod nm;
pub mod routing;
pub mod systemd;

use std::collections::HashMap;
use std::net::Ipv4Addr;
use std::path::Path;
use std::sync::Arc;
use std::time::Duration;

use rpi_netmgr_core::{
    Error, Result,
    hotspot::{HotspotBackend, HotspotProfile, Lease, LinkState, MacAddr},
    routing::RoutingBackend,
    vpn::{UnitState, VpnBackend},
    wifi::{
        AppProfile, BoxFuture, ConnRef, ConnectErrorCode, ConnectFailure, ConnectRequest,
        Connected, Interface, WifiBackend, WifiNetwork,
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

    fn app_profiles(&self) -> BoxFuture<'_, Result<Vec<AppProfile>>> {
        Box::pin(async { Err(Error::Unavailable(UNAVAILABLE.into())) })
    }
}

/// The hotspot backend for this platform.
pub fn hotspot_backend() -> Arc<dyn HotspotBackend> {
    #[cfg(target_os = "linux")]
    {
        Arc::new(hotspot::NmHotspotBackend::new())
    }
    #[cfg(not(target_os = "linux"))]
    {
        Arc::new(UnavailableHotspotBackend)
    }
}

/// A hotspot backend for platforms without NetworkManager and systemd:
/// every change fails with [`Error::Unavailable`] (503), nftables counts as
/// not installed, every hotspot is off and has no stations or leases. Configs
/// can still be stored, listed and deleted for development (`delete` only
/// works for a disabled hotspot, which is the only kind there can be).
#[derive(Debug, Clone, Copy, Default)]
#[cfg_attr(target_os = "linux", allow(dead_code))]
pub struct UnavailableHotspotBackend;

#[cfg_attr(target_os = "linux", allow(dead_code))]
const HOTSPOT_UNAVAILABLE: &str = "hotspots are only supported on Linux";

impl HotspotBackend for UnavailableHotspotBackend {
    fn apply_profile<'a>(
        &'a self,
        _iface: &'a str,
        _profile: &'a HotspotProfile,
    ) -> BoxFuture<'a, Result<()>> {
        Box::pin(async { Err(Error::Unavailable(HOTSPOT_UNAVAILABLE.into())) })
    }

    fn activate<'a>(&'a self, _iface: &'a str) -> BoxFuture<'a, Result<()>> {
        Box::pin(async { Err(Error::Unavailable(HOTSPOT_UNAVAILABLE.into())) })
    }

    /// Nothing can be active, so there is nothing to deactivate.
    fn deactivate<'a>(&'a self, _iface: &'a str) -> BoxFuture<'a, Result<()>> {
        Box::pin(async { Ok(()) })
    }

    /// No profile can exist, so there is nothing to delete.
    fn delete_profile<'a>(&'a self, _iface: &'a str) -> BoxFuture<'a, Result<()>> {
        Box::pin(async { Ok(()) })
    }

    fn link_state<'a>(&'a self, _iface: &'a str) -> BoxFuture<'a, Result<LinkState>> {
        Box::pin(async { Ok(LinkState::Off) })
    }

    fn stations<'a>(&'a self, _iface: &'a str) -> BoxFuture<'a, Result<Vec<MacAddr>>> {
        Box::pin(async { Ok(Vec::new()) })
    }

    fn leases<'a>(&'a self, _iface: &'a str) -> BoxFuture<'a, Result<Vec<Lease>>> {
        Box::pin(async { Ok(Vec::new()) })
    }

    fn apply_firewall<'a>(&'a self, _path: &'a Path) -> BoxFuture<'a, Result<()>> {
        Box::pin(async { Err(Error::Unavailable(HOTSPOT_UNAVAILABLE.into())) })
    }

    fn firewall_available(&self) -> bool {
        false
    }

    /// No profile can exist.
    fn ap_profile_ifaces(&self) -> BoxFuture<'_, Result<Vec<String>>> {
        Box::pin(async { Ok(Vec::new()) })
    }
}

/// The policy-routing backend for this platform.
pub fn routing_backend() -> Arc<dyn RoutingBackend> {
    #[cfg(target_os = "linux")]
    {
        Arc::new(routing::SystemdRouting::new())
    }
    #[cfg(not(target_os = "linux"))]
    {
        Arc::new(UnavailableRoutingBackend)
    }
}

/// A routing backend for platforms without systemd and nftables: the tools
/// count as not installed, every load fails with [`Error::Unavailable`] and
/// there are no gateways. Routes can still be stored, listed, reordered and
/// deleted for development.
#[derive(Debug, Clone, Copy, Default)]
#[cfg_attr(target_os = "linux", allow(dead_code))]
pub struct UnavailableRoutingBackend;

#[cfg_attr(target_os = "linux", allow(dead_code))]
const ROUTING_UNAVAILABLE: &str = "policy routes are only supported on Linux";

impl RoutingBackend for UnavailableRoutingBackend {
    fn apply_ip<'a>(&'a self, _path: &'a Path) -> BoxFuture<'a, Result<()>> {
        Box::pin(async { Err(Error::Unavailable(ROUTING_UNAVAILABLE.into())) })
    }

    fn apply_nft<'a>(&'a self, _path: &'a Path) -> BoxFuture<'a, Result<()>> {
        Box::pin(async { Err(Error::Unavailable(ROUTING_UNAVAILABLE.into())) })
    }

    fn enable_forwarding(&self) -> BoxFuture<'_, Result<()>> {
        Box::pin(async { Err(Error::Unavailable(ROUTING_UNAVAILABLE.into())) })
    }

    fn read_forwarding(&self) -> BoxFuture<'_, Result<(u8, u8)>> {
        Box::pin(async { Err(Error::Unavailable(ROUTING_UNAVAILABLE.into())) })
    }

    fn restore_forwarding(&self, _ip_forward: u8, _rp_filter: u8) -> BoxFuture<'_, Result<()>> {
        Box::pin(async { Err(Error::Unavailable(ROUTING_UNAVAILABLE.into())) })
    }

    fn tools_available(&self) -> bool {
        false
    }

    fn default_gateways(&self) -> BoxFuture<'_, Result<HashMap<String, Ipv4Addr>>> {
        Box::pin(async { Ok(HashMap::new()) })
    }
}
