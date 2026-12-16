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

/// RFC1918: 10/8, 172.16/12, 192.168/16.
fn is_rfc1918(ip: Ipv4Addr) -> bool {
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
/// - If `prefer_iface` is set, only that interface is used (it is honored even
///   if its name looks virtual, because it was configured explicitly).
/// - Otherwise virtual interfaces (`lo`, `docker*`, `br-*`, `veth*`, `virbr*`)
///   are skipped, and wired (`eth*`, `en*`) ranks before wireless (`wl*`),
///   which ranks before others. Ties break by interface name, then IP.
pub fn select_ip(
    candidates: &[(String, Ipv4Addr)],
    prefer_iface: Option<&str>,
) -> Option<Ipv4Addr> {
    candidates
        .iter()
        .filter(|(_, ip)| is_rfc1918(*ip))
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
/// Otherwise the host's interfaces are enumerated and [`select_ip`] is used.
pub fn current_net_info(bind_addr: SocketAddr, prefer_iface: Option<&str>) -> NetInfo {
    net_info_with(bind_addr, prefer_iface, ipv4_candidates)
}

fn net_info_with(
    bind_addr: SocketAddr,
    prefer_iface: Option<&str>,
    candidates: impl FnOnce() -> Vec<(String, Ipv4Addr)>,
) -> NetInfo {
    let ip = match bind_addr.ip() {
        IpAddr::V4(ip) if !ip.is_unspecified() => Some(ip),
        _ => select_ip(&candidates(), prefer_iface),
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

#[cfg(test)]
mod tests {
    use super::*;

    fn c(list: &[(&str, &str)]) -> Vec<(String, Ipv4Addr)> {
        list.iter()
            .map(|(i, ip)| (i.to_string(), ip.parse().unwrap()))
            .collect()
    }

    fn ip(s: &str) -> Option<Ipv4Addr> {
        Some(s.parse().unwrap())
    }

    #[test]
    fn empty_input_is_none() {
        assert_eq!(select_ip(&[], None), None);
        assert_eq!(select_ip(&[], Some("eth0")), None);
    }

    #[test]
    fn only_rfc1918_addresses() {
        let cands = c(&[
            ("eth0", "8.8.8.8"),
            ("eth1", "127.0.0.1"),
            ("eth2", "169.254.3.4"),
            ("eth3", "172.32.0.1"),
            ("eth4", "172.15.0.1"),
            ("eth5", "192.169.1.1"),
        ]);
        assert_eq!(select_ip(&cands, None), None);

        for addr in ["10.1.2.3", "172.16.0.1", "172.31.255.254", "192.168.1.20"] {
            let mut list = cands.clone();
            list.push(("wlan9".into(), addr.parse().unwrap()));
            assert_eq!(select_ip(&list, None), ip(addr), "{addr}");
        }
    }

    #[test]
    fn virtual_interfaces_skipped() {
        let cands = c(&[
            ("lo", "10.0.0.1"),
            ("docker0", "172.17.0.1"),
            ("br-abc123", "172.18.0.1"),
            ("veth1234", "172.19.0.1"),
            ("virbr0", "192.168.122.1"),
        ]);
        assert_eq!(select_ip(&cands, None), None);

        let mut with_real = cands.clone();
        with_real.push(("usb0".into(), "192.168.7.2".parse().unwrap()));
        assert_eq!(select_ip(&with_real, None), ip("192.168.7.2"));
    }

    #[test]
    fn wired_before_wireless_before_other() {
        let cands = c(&[
            ("usb0", "10.0.0.1"),
            ("wlan0", "192.168.1.30"),
            ("eth0", "192.168.1.20"),
        ]);
        assert_eq!(select_ip(&cands, None), ip("192.168.1.20"));

        let cands = c(&[("usb0", "10.0.0.1"), ("wlp2s0", "192.168.1.30")]);
        assert_eq!(select_ip(&cands, None), ip("192.168.1.30"));

        let cands = c(&[("wlan0", "192.168.1.30"), ("enp3s0", "10.9.9.9")]);
        assert_eq!(select_ip(&cands, None), ip("10.9.9.9"));
    }

    #[test]
    fn prefer_iface_honored() {
        let cands = c(&[
            ("eth0", "192.168.1.20"),
            ("wlan0", "192.168.1.30"),
            ("wlan1", "8.8.8.8"),
            ("docker0", "172.17.0.1"),
        ]);
        assert_eq!(select_ip(&cands, Some("wlan0")), ip("192.168.1.30"));
        // Preferred interface has only a public IP → None, no fallback.
        assert_eq!(select_ip(&cands, Some("wlan1")), None);
        // Preferred interface missing → None.
        assert_eq!(select_ip(&cands, Some("eth9")), None);
        // Explicit preference wins over the virtual-interface filter.
        assert_eq!(select_ip(&cands, Some("docker0")), ip("172.17.0.1"));
    }

    #[test]
    fn deterministic_tie_break() {
        let a = c(&[
            ("eth1", "192.168.1.5"),
            ("eth0", "192.168.1.9"),
            ("eth0", "192.168.1.7"),
        ]);
        let mut b = a.clone();
        b.reverse();
        assert_eq!(select_ip(&a, None), ip("192.168.1.7"));
        assert_eq!(select_ip(&b, None), ip("192.168.1.7"));
    }

    #[test]
    fn specific_bind_ip_reported_directly() {
        let bind: SocketAddr = "192.168.5.5:9000".parse().unwrap();
        let info = net_info_with(bind, None, || panic!("must not enumerate"));
        assert_eq!(info.ip, ip("192.168.5.5"));
        assert_eq!(info.port, 9000);
        assert_eq!(info.version, env!("CARGO_PKG_VERSION"));
    }

    #[test]
    fn unspecified_bind_uses_select_ip() {
        let bind: SocketAddr = "0.0.0.0:8080".parse().unwrap();
        let cands = || c(&[("wlan0", "192.168.1.30"), ("eth0", "10.0.0.2")]);
        let info = net_info_with(bind, None, cands);
        assert_eq!(info.ip, ip("10.0.0.2"));
        assert_eq!(info.port, 8080);

        let info = net_info_with(bind, Some("wlan0"), cands);
        assert_eq!(info.ip, ip("192.168.1.30"));

        let info = net_info_with(bind, None, Vec::new);
        assert_eq!(info.ip, None);

        let v6: SocketAddr = "[::]:8080".parse().unwrap();
        assert_eq!(net_info_with(v6, None, cands).ip, ip("10.0.0.2"));
    }

    #[test]
    fn current_net_info_smoke() {
        // Real enumeration: just check it runs and keeps the port.
        let bind: SocketAddr = "0.0.0.0:8080".parse().unwrap();
        let info = current_net_info(bind, None);
        assert_eq!(info.port, 8080);
        if let Some(found) = info.ip {
            assert!(is_rfc1918(found));
        }
    }

    #[test]
    fn json_shape() {
        let info = NetInfo {
            ip: ip("192.168.1.20"),
            port: 8080,
            version: "0.1.0",
        };
        assert_eq!(
            String::from_utf8(info.to_json_bytes()).unwrap(),
            r#"{"ip":"192.168.1.20","port":8080,"version":"0.1.0"}"#
        );

        let none = NetInfo { ip: None, ..info };
        assert_eq!(
            String::from_utf8(none.to_json_bytes()).unwrap(),
            r#"{"ip":null,"port":8080,"version":"0.1.0"}"#
        );
    }
}
