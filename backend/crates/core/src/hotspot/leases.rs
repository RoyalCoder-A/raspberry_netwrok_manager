//! dnsmasq lease parsing and the client list merge.

use std::collections::{BTreeMap, BTreeSet};
use std::net::Ipv4Addr;

use super::{Client, MacAddr};

/// Max hostname length kept from a lease (longer ones become `None`).
const HOSTNAME_MAX_LEN: usize = 253;

/// One DHCPv4 lease from a dnsmasq lease file.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Lease {
    /// Expiry as a Unix timestamp in seconds; `0` means infinite.
    pub expiry: u64,
    pub mac: MacAddr,
    pub ip: Ipv4Addr,
    /// `None` when dnsmasq stored `*` (no hostname) or the name is unusable.
    pub hostname: Option<String>,
}

/// Parses a dnsmasq lease file (`/var/lib/NetworkManager/dnsmasq-<iface>.leases`).
///
/// Each line is `expiry mac ip hostname clientid`. Lines that don't match
/// (too few fields, a bad number, MAC or IPv4, the IPv6 `duid` line, …) are
/// ignored. A hostname of `*`, one with control characters or one longer than
/// 253 bytes becomes `None`. Never panics.
pub fn parse_leases(content: &str) -> Vec<Lease> {
    content.lines().filter_map(parse_line).collect()
}

fn parse_line(line: &str) -> Option<Lease> {
    let mut fields = line.split_ascii_whitespace();
    let expiry = fields.next()?.parse::<u64>().ok()?;
    let mac = fields.next()?.parse::<MacAddr>().ok()?;
    let ip = fields.next()?.parse::<Ipv4Addr>().ok()?;
    let hostname = fields.next()?;
    let hostname = (hostname != "*"
        && hostname.len() <= HOSTNAME_MAX_LEN
        && !hostname.chars().any(char::is_control))
    .then(|| hostname.to_owned());
    Some(Lease {
        expiry,
        mac,
        ip,
        hostname,
    })
}

/// Merges associated stations, leases and blocked MACs into one row per MAC.
///
/// - `connected` is true for MACs in `stations`.
/// - `ip`/`hostname` come from the lease of that MAC with the latest expiry;
///   leases that expired before `now` (Unix seconds) are ignored (`0` never
///   expires).
/// - `blocked` is true for MACs in `blocked`.
///
/// Sorted: connected first, then by MAC.
pub(crate) fn merge_clients(
    stations: &[MacAddr],
    leases: &[Lease],
    blocked: &BTreeSet<MacAddr>,
    now: u64,
) -> Vec<Client> {
    let connected: BTreeSet<MacAddr> = stations.iter().copied().collect();
    let mut by_mac: BTreeMap<MacAddr, &Lease> = BTreeMap::new();
    for lease in leases.iter().filter(|l| l.expiry == 0 || l.expiry >= now) {
        let newer = by_mac
            .get(&lease.mac)
            .is_none_or(|cur| lease_rank(lease) > lease_rank(cur));
        if newer {
            by_mac.insert(lease.mac, lease);
        }
    }

    let macs: BTreeSet<MacAddr> = connected
        .iter()
        .chain(by_mac.keys())
        .chain(blocked.iter())
        .copied()
        .collect();
    let mut clients: Vec<Client> = macs
        .into_iter()
        .map(|mac| {
            let lease = by_mac.get(&mac);
            Client {
                mac,
                ip: lease.map(|l| l.ip),
                hostname: lease.and_then(|l| l.hostname.clone()),
                connected: connected.contains(&mac),
                blocked: blocked.contains(&mac),
            }
        })
        .collect();
    clients.sort_by(|a, b| b.connected.cmp(&a.connected).then(a.mac.cmp(&b.mac)));
    clients
}

/// Orders leases of one MAC: infinite (`0`) beats any finite expiry, then
/// the later expiry wins.
fn lease_rank(lease: &Lease) -> u64 {
    if lease.expiry == 0 {
        u64::MAX
    } else {
        lease.expiry
    }
}
