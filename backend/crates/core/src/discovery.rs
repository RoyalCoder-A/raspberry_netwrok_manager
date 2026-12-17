//! Discovery of the Pi's private IPv4 address, reported to phones over BLE.
//!
//! Interface enumeration uses the OS API (via the `if-addrs` crate); no shell
//! commands are run.

use std::net::{IpAddr, Ipv4Addr, SocketAddr};

use serde::Serialize;

/// What a phone needs to reach the REST API.
#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
pub struct NetInfo {
    /// Best private IPv4 address, or `None` if the Pi is not on a network yet.
    pub ip: Option<Ipv4Addr>,
    /// HTTP port of the REST API.
    pub port: u16,
    /// Backend version.
    pub version: &'static str,
}

impl NetInfo {
    /// UTF-8 JSON: `{"ip":"x.x.x.x"|null,"port":N,"version":"…"}`.
    pub fn to_json_bytes(&self) -> Vec<u8> {
        // Serializing this plain struct into a Vec cannot fail.
        serde_json::to_vec(self).expect("NetInfo serializes to JSON")
    }
}

/// Interfaces that are never reported unless explicitly preferred.
fn is_virtual(iface: &str) -> bool {
    iface == "lo"
        || ["docker", "br-", "veth", "virbr"]
            .iter()
            .any(|p| iface.starts_with(p))
}

/// Whether `ip` is a private RFC1918 address: 10/8, 172.16/12, 192.168/16.
pub fn is_rfc1918(ip: Ipv4Addr) -> bool {
    let [a, b, ..] = ip.octets();
    a == 10 || (a == 172 && (16..=31).contains(&b)) || (a == 192 && b == 168)
}

/// Lower is better: wired, then wireless, then everything else.
fn iface_rank(iface: &str) -> u8 {
    if iface.starts_with("eth") || iface.starts_with("en") {
        0
    } else if iface.starts_with("wl") {
        1
    } else {
        2
    }
}

/// Picks the single best private IPv4 from `(interface, address)` candidates.
///
/// - Only RFC1918 addresses are considered.
/// - Interfaces in `exclude` are never used, not even as `prefer_iface`.
///   These are the interfaces running a hotspot: their address is the
///   hotspot gateway (`10.42.k.1`), which the phone can't reach over its
///   uplink.
/// - If `prefer_iface` is set, only that interface is used (it is honored even
///   if its name looks virtual, because it was configured explicitly).
/// - Otherwise virtual interfaces (`lo`, `docker*`, `br-*`, `veth*`, `virbr*`)
///   are skipped, and wired (`eth*`, `en*`) ranks before wireless (`wl*`),
///   which ranks before others. Ties break by interface name, then IP.
pub fn select_ip(
    candidates: &[(String, Ipv4Addr)],
    prefer_iface: Option<&str>,
    exclude: &[String],
) -> Option<Ipv4Addr> {
    candidates
        .iter()
        .filter(|(_, ip)| is_rfc1918(*ip))
        .filter(|(iface, _)| !exclude.contains(iface))
        .filter(|(iface, _)| match prefer_iface {
            Some(pref) => iface == pref,
            None => !is_virtual(iface),
        })
        .min_by(|(ia, a), (ib, b)| {
            (iface_rank(ia), ia.as_str(), a).cmp(&(iface_rank(ib), ib.as_str(), b))
        })
        .map(|(_, ip)| *ip)
}

/// Current info for the server bound to `bind_addr`.
///
/// If `bind_addr` is a specific (non-unspecified) IPv4, it is reported as is.
/// Otherwise the host's interfaces are enumerated and [`select_ip`] is used,
/// skipping the interfaces in `exclude` (those with a hotspot enabled, see
/// [`crate::wifi::WifiService::hotspot_ifaces`]).
pub fn current_net_info(
    bind_addr: SocketAddr,
    prefer_iface: Option<&str>,
    exclude: &[String],
) -> NetInfo {
    net_info_with(bind_addr, prefer_iface, exclude, ipv4_candidates)
}

fn net_info_with(
    bind_addr: SocketAddr,
    prefer_iface: Option<&str>,
    exclude: &[String],
    candidates: impl FnOnce() -> Vec<(String, Ipv4Addr)>,
) -> NetInfo {
    let ip = match bind_addr.ip() {
        IpAddr::V4(ip) if !ip.is_unspecified() => Some(ip),
        _ => select_ip(&candidates(), prefer_iface, exclude),
    };
    NetInfo {
        ip,
        port: bind_addr.port(),
        version: env!("CARGO_PKG_VERSION"),
    }
}

/// IPv4 addresses of all host interfaces. Enumeration errors yield an empty
/// list, which is reported as `"ip": null`.
fn ipv4_candidates() -> Vec<(String, Ipv4Addr)> {
    if_addrs::get_if_addrs()
        .unwrap_or_default()
        .into_iter()
        .filter_map(|iface| match iface.addr {
            if_addrs::IfAddr::V4(v4) => Some((iface.name, v4.ip)),
            if_addrs::IfAddr::V6(_) => None,
        })
        .collect()
}
