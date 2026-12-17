//! The live network state a reconcile renders from: interface addresses
//! (via `getifaddrs`), default gateways (the `/proc/net/route` parser lives
//! here; the backend reads the file), the hotspots and the VPN configs.

use std::collections::{BTreeMap, HashMap};
use std::net::Ipv4Addr;

use super::model::Ipv4Net;
use crate::wifi::validate_iface_name;

/// `/proc/net/route`: the IPv4 main routing table as text.
pub const PROC_NET_ROUTE: &str = "/proc/net/route";
/// Max bytes a backend reads from [`PROC_NET_ROUTE`].
pub const PROC_NET_ROUTE_MAX_BYTES: u64 = 64 * 1024;

/// The first IPv4 address of an interface and its subnet.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct IfaceAddr {
    pub addr: Ipv4Addr,
    pub net: Ipv4Net,
}

/// A configured hotspot: subnet index `k` (`10.42.k.0/24`) and whether it
/// is enabled.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct HotspotSubnet {
    pub subnet: u8,
    pub enabled: bool,
}

impl HotspotSubnet {
    /// `10.42.k.0/24`.
    pub fn net(self) -> Ipv4Net {
        Ipv4Net::new(
            crate::hotspot::gateway(self.subnet),
            crate::hotspot::SUBNET_PREFIX,
        )
    }

    /// `10.42.k.1`, the Pi's address on the hotspot.
    pub fn gateway(self) -> Ipv4Addr {
        crate::hotspot::gateway(self.subnet)
    }
}

/// Everything [`super::render`] needs to know about the live system.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Snapshot {
    /// First IPv4 address per interface (interfaces without one are absent).
    pub ifaces: BTreeMap<String, IfaceAddr>,
    /// Every IPv4 subnet configured on any interface (lo included).
    pub connected: Vec<Ipv4Net>,
    /// Default gateway per interface (lowest metric).
    pub gateways: HashMap<String, Ipv4Addr>,
    /// Configured hotspots per interface.
    pub hotspots: BTreeMap<String, HotspotSubnet>,
    /// Stored VPN configs: id → name.
    pub vpns: BTreeMap<u8, String>,
}

impl Snapshot {
    /// Fills `ifaces` and `connected` from `getifaddrs` (a cheap syscall).
    /// Enumeration errors yield no interfaces. Interfaces with an invalid
    /// name are skipped.
    pub(crate) fn read_addresses(&mut self) {
        self.ifaces.clear();
        self.connected.clear();
        for iface in if_addrs::get_if_addrs().unwrap_or_default() {
            let if_addrs::IfAddr::V4(v4) = iface.addr else {
                continue;
            };
            if validate_iface_name(&iface.name).is_err() {
                continue;
            }
            let net = Ipv4Net::from_netmask(v4.ip, v4.netmask);
            self.connected.push(net);
            self.ifaces
                .entry(iface.name)
                .or_insert(IfaceAddr { addr: v4.ip, net });
        }
    }
}

/// Parses `/proc/net/route` into the default gateway of each interface.
///
/// Lines: `Iface Destination Gateway Flags RefCnt Use Metric Mask …`
/// (whitespace separated, addresses as 8 hex digits of the kernel's
/// in-memory `__be32`, so the bytes in native order are the octets). A
/// default route has destination and mask `00000000` and the flags `RTF_UP`
/// (`0x1`) and `RTF_GATEWAY` (`0x2`). For several defaults on one interface
/// the lowest metric wins. The header, malformed lines and invalid
/// interface names are skipped.
pub fn parse_proc_net_route(text: &str) -> HashMap<String, Ipv4Addr> {
    const RTF_UP: u32 = 0x1;
    const RTF_GATEWAY: u32 = 0x2;
    let hex = |s: &str| {
        (s.len() == 8 && s.bytes().all(|b| b.is_ascii_hexdigit()))
            .then(|| u32::from_str_radix(s, 16).ok())
            .flatten()
    };
    let mut best: HashMap<String, (u32, Ipv4Addr)> = HashMap::new();
    for line in text.lines() {
        let fields: Vec<&str> = line.split_whitespace().collect();
        if fields.len() < 8 {
            continue;
        }
        let (iface, dest, gw, flags, metric, mask) = (
            fields[0], fields[1], fields[2], fields[3], fields[6], fields[7],
        );
        if validate_iface_name(iface).is_err() {
            continue;
        }
        let (Some(dest), Some(gw), Some(mask)) = (hex(dest), hex(gw), hex(mask)) else {
            continue;
        };
        let Ok(flags) = u32::from_str_radix(flags, 16) else {
            continue;
        };
        let Ok(metric) = metric.parse::<u32>() else {
            continue;
        };
        if dest != 0 || mask != 0 || flags & (RTF_UP | RTF_GATEWAY) != RTF_UP | RTF_GATEWAY {
            continue;
        }
        let gw = Ipv4Addr::from(gw.to_ne_bytes());
        if gw.is_unspecified() {
            continue;
        }
        match best.get(iface) {
            Some((m, _)) if *m <= metric => {}
            _ => {
                best.insert(iface.to_owned(), (metric, gw));
            }
        }
    }
    best.into_iter().map(|(k, (_, gw))| (k, gw)).collect()
}
