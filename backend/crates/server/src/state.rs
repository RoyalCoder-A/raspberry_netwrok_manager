use std::{net::SocketAddr, sync::Arc};

use rpi_netmgr_core::{
    hotspot::HotspotService, routing::RouteService, token::ApiToken, vpn::VpnService,
    wifi::WifiService,
};

/// Shared application state, cloned into every handler.
///
/// Keep it cheap to clone: wrap heavy members in `Arc`.
#[derive(Debug, Clone)]
pub struct AppState {
    /// Wi-Fi management (per-interface operations live inside).
    pub wifi: Arc<WifiService>,
    /// OpenVPN config management (per-config operations live inside).
    pub vpn: Arc<VpnService>,
    /// Hotspot management (shares `wifi`'s per-interface exclusion).
    pub hotspot: Arc<HotspotService>,
    /// Policy routes (reads the hotspot and VPN services live).
    pub routes: Arc<RouteService>,
    /// The API bearer token. `Debug` is redacted.
    pub token: Arc<ApiToken>,
    /// The HTTP listen address; its port is reported by `GET /network`.
    pub bind_addr: SocketAddr,
    /// Preferred interface for the reported primary IP (`BLE_IFACE`).
    pub ble_iface: Option<String>,
}
