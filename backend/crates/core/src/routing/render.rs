//! Pure rendering: routes + [`Snapshot`] → the nftables ruleset, the
//! `ip -batch` file and the per-route status before loading.
//!
//! Every value written comes from a parsed type ([`Ipv4Net`], [`Ipv4Addr`],
//! [`IfaceName`] / validated interface names, numeric ids); no user string
//! is copied verbatim.
//!
//! ## nftables (`table ip rpi_netmgr_routes`, replaced as a whole)
//!
//! ```text
//! table ip rpi_netmgr_routes
//! delete table ip rpi_netmgr_routes
//! table ip rpi_netmgr_routes {
//!   chain rt_dns_pre  { type nat hook prerouting priority -100; policy accept;
//!     iifname "wlan1" ip saddr 10.42.1.0/24 ip daddr 10.42.1.1 meta l4proto { tcp, udp } th dport 53 dnat to 1.1.1.1 }
//!   chain rt_dns_out  { type nat hook output priority -100; policy accept;
//!     meta mark != 0x5300 ip daddr != 127.0.0.0/8 fib daddr type != local meta l4proto { tcp, udp } th dport 53 dnat to 1.1.1.1 }
//!   chain rt_mark_pre { type filter hook prerouting priority -90; policy accept;
//!     ct direction reply return
//!     fib daddr type local return
//!     iifname "wlan1" ip saddr != 10.42.1.0/24 return
//!     iifname "wlan1" ip saddr 10.42.1.0/24 ip daddr != { … } meta mark set 0x5201 ct mark set 0x5252 return
//!     ip saddr 192.168.1.50/32 ip daddr 8.8.8.8/32 drop }
//!   chain rt_mark_out { type route hook output priority -90; policy accept;
//!     ct direction reply return
//!     fib daddr type local return
//!     meta mark 0x5300 return
//!     ip daddr != { … } meta mark set 0x5202 ct mark set 0x5252 return }
//!   chain rt_forward { type filter hook forward priority -160; policy accept;
//!     meta mark & 0xff00 == 0x5200 ct mark set 0x5252 accept }
//!   chain rt_postnat { type nat hook postrouting priority 100; policy accept;
//!     meta mark & 0xff00 == 0x5200 oifname != "lo" masquerade }
//!   chain rt_guard { type filter hook postrouting priority 0; policy accept;
//!     meta mark 0x5201 oifname != "rvpn3" drop }
//! }
//! ```
//!
//! `rt_mark_pre` has one `iifname "<hs>" ip saddr != <hs subnet> return` per
//! enabled hotspot after the skip rules, so a custom-CIDR source never
//! matches packets entering a hotspot unless they come from that hotspot's
//! own subnet. `rt_dns_out` is only rendered while the first This Pi route with
//! a DNS server has its target up (with it down, the Pi's own resolver must
//! keep working, e.g. for OpenVPN to resolve its `remote`). There is no
//! hotspot destination (NetworkManager's shared mode rejects every new flow
//! into a hotspot).
//!
//! Without any rendered rule only the first two lines remain (the table is
//! removed). `nft -f` loads the file atomically.
//!
//! ## `ip -force -batch`
//!
//! First everything we own is removed, with commands that never fail:
//! `rule flush priority P` for P in 10000..=10031, and for each table T in
//! 1001..=1032 `route replace <placeholder> table T` (creates the table, so
//! the flush can't fail with "table does not exist"), `route flush table T`,
//! `route replace <placeholder> table T`, `route del <placeholder> table T`
//! (the placeholder is the kill-switch `unreachable` route, so it is gone
//! afterwards whatever types `flush` covers). Then, per rendered
//! VPN/interface route: the table contents and its fwmark rule. A non-zero
//! exit status therefore means an add failed.

use std::collections::BTreeSet;
use std::fmt::Write as _;
use std::net::Ipv4Addr;

use super::model::{Destination, Ipv4Net, RouteConfig, RouteStatus, Source, Via, minimize};
use super::snapshot::Snapshot;
use super::{
    CT_MARK, MARK_BASE, MARK_MASK, MAX_ROUTES, NFT_TABLE, PRIORITY_BASE, RULE_MARK_MASK,
    TABLE_BASE, UNREACHABLE_METRIC, VPN_SOCKET_MARK,
};
use crate::vpn::device_name;

/// fwmark of route `id`: `0x5200 | id`.
pub fn route_mark(id: u8) -> u32 {
    MARK_BASE | u32::from(id)
}

/// Routing table of route `id`: `1000 + id`.
pub fn route_table(id: u8) -> u32 {
    TABLE_BASE + u32::from(id)
}

/// `ip rule` priority of the route at list position `pos` (0-based).
pub fn route_priority(pos: usize) -> u32 {
    PRIORITY_BASE + pos as u32
}

/// Destinations the Internet destination never matches besides the
/// connected subnets.
const ALWAYS_EXCLUDED: [(Ipv4Addr, u8); 3] = [
    (Ipv4Addr::new(127, 0, 0, 0), 8),
    (Ipv4Addr::new(224, 0, 0, 0), 4),
    (Ipv4Addr::new(255, 255, 255, 255), 32),
];

/// The status of one route before loading, plus whether it rendered rules.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct PlannedStatus {
    pub id: u8,
    pub status: RouteStatus,
    pub detail: Option<String>,
    /// Rules were rendered for this route (so a failed load affects it).
    pub rendered: bool,
}

/// Output of [`render`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct RenderOutput {
    pub nft: String,
    pub ip: String,
    /// One entry per route, in list order.
    pub statuses: Vec<PlannedStatus>,
    /// At least one route is enabled.
    pub any_enabled: bool,
}

/// One source match: optional input interface and source network. Both
/// `None` = This Pi (no source match, `rt_mark_out`).
#[derive(Debug, Clone, PartialEq, Eq)]
struct SrcMatch {
    iif: Option<String>,
    saddr: Option<Ipv4Net>,
    /// The Pi's address on the hotspot (DNS DNAT target match), for hotspot
    /// sources only.
    hotspot_gw: Option<Ipv4Addr>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum DstMatch {
    Internet,
    Net(Ipv4Net),
}

/// What the table of a VPN/interface route contains when its target is up.
#[derive(Debug, Clone, PartialEq, Eq)]
enum TargetRoutes {
    Vpn {
        dev: String,
    },
    Iface {
        dev: String,
        gw: Option<Ipv4Addr>,
        net: Option<Ipv4Net>,
    },
}

/// A resolved, rendered route.
#[derive(Debug, Clone, PartialEq, Eq)]
struct Resolved {
    id: u8,
    pos: usize,
    this_pi: bool,
    sources: Vec<SrcMatch>,
    dests: Vec<DstMatch>,
    /// `None` = Block.
    mark: Option<MarkTarget>,
    dns: Option<Ipv4Addr>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct MarkTarget {
    /// Output device the `rt_guard` chain allows (`rvpn<id>` or the interface).
    dev: String,
    kill_switch: bool,
    /// Table contents, `None` while the target is down.
    up: Option<TargetRoutes>,
}

/// Renders the nftables ruleset and the ip batch for `routes` (list order)
/// against `snap`, and the per-route status before loading.
pub(crate) fn render(routes: &[RouteConfig], snap: &Snapshot) -> RenderOutput {
    let mut statuses = Vec::with_capacity(routes.len());
    let mut resolved = Vec::new();
    for (pos, route) in routes.iter().enumerate() {
        if !route.settings.enabled {
            statuses.push(PlannedStatus {
                id: route.id,
                status: RouteStatus::Disabled,
                detail: None,
                rendered: false,
            });
            continue;
        }
        let (status, r) = resolve(pos, route, snap);
        statuses.push(PlannedStatus {
            rendered: r.is_some(),
            ..status
        });
        resolved.extend(r);
    }
    RenderOutput {
        nft: render_nft(&resolved, snap),
        ip: render_ip(&resolved),
        statuses,
        any_enabled: routes.iter().any(|r| r.settings.enabled),
    }
}

/// Resolves one enabled route.
fn resolve(pos: usize, route: &RouteConfig, snap: &Snapshot) -> (PlannedStatus, Option<Resolved>) {
    let s = &route.settings;
    let mut errors: Vec<String> = Vec::new();
    let mut waits: Vec<String> = Vec::new();

    // Sources.
    let mut sources = Vec::new();
    let this_pi = s.sources.contains(&Source::ThisPi);
    for source in &s.sources {
        match source {
            Source::ThisPi => sources.push(SrcMatch {
                iif: None,
                saddr: None,
                hotspot_gw: None,
            }),
            Source::AllHotspots => {
                let before = sources.len();
                for (iface, hs) in snap.hotspots.iter().filter(|(_, h)| h.enabled) {
                    sources.push(SrcMatch {
                        iif: Some(iface.clone()),
                        saddr: Some(hs.net()),
                        hotspot_gw: Some(hs.gateway()),
                    });
                }
                if sources.len() == before {
                    waits.push("no hotspot is enabled".into());
                }
            }
            Source::Hotspot { iface } => match snap.hotspots.get(iface.as_str()) {
                None => errors.push(format!("no hotspot is configured on {iface}")),
                Some(hs) if !hs.enabled => waits.push(format!("the hotspot on {iface} is off")),
                Some(hs) => sources.push(SrcMatch {
                    iif: Some(iface.to_string()),
                    saddr: Some(hs.net()),
                    hotspot_gw: Some(hs.gateway()),
                }),
            },
            Source::LocalNetwork { iface } => match snap.ifaces.get(iface.as_str()) {
                None => waits.push(format!("{iface} has no IPv4 address")),
                Some(a) => sources.push(SrcMatch {
                    iif: Some(iface.to_string()),
                    saddr: Some(a.net),
                    hotspot_gw: None,
                }),
            },
            Source::Cidr { cidr } => sources.push(SrcMatch {
                iif: None,
                saddr: Some(*cidr),
                hotspot_gw: None,
            }),
        }
    }

    // Destinations.
    let mut dests = Vec::new();
    for dest in &s.destinations {
        match dest {
            Destination::Internet => dests.push(DstMatch::Internet),
            Destination::LocalNetwork { iface } => match snap.ifaces.get(iface.as_str()) {
                None => waits.push(format!("{iface} has no IPv4 address")),
                Some(a) => dests.push(DstMatch::Net(a.net)),
            },
            Destination::Cidr { cidr } => dests.push(DstMatch::Net(*cidr)),
        }
    }
    dests.dedup();

    // Target.
    let mut target_down: Option<String> = None;
    let mark = match &s.via {
        Via::Block => None,
        Via::Vpn { id } => {
            let dev = device_name(*id);
            let up = match snap.vpns.get(id) {
                None => {
                    errors.push(format!("VPN {id} not found"));
                    None
                }
                Some(name) if !snap.ifaces.contains_key(&dev) => {
                    target_down = Some(format!("VPN {name} is not connected"));
                    None
                }
                Some(_) => Some(TargetRoutes::Vpn { dev: dev.clone() }),
            };
            Some(MarkTarget {
                dev,
                kill_switch: s.kill_switch,
                up,
            })
        }
        Via::Interface { iface } => {
            let dev = iface.to_string();
            let up = match snap.ifaces.get(iface.as_str()) {
                None => {
                    target_down = Some(format!("{iface} is not connected"));
                    None
                }
                Some(a) => Some(TargetRoutes::Iface {
                    dev: dev.clone(),
                    gw: snap.gateways.get(iface.as_str()).copied(),
                    net: Some(a.net),
                }),
            };
            Some(MarkTarget {
                dev,
                kill_switch: s.kill_switch,
                up,
            })
        }
    };

    let renders = !sources.is_empty() && !dests.is_empty();
    let (status, detail) = if let Some(e) = errors.first() {
        let mut detail = e.clone();
        if renders
            && mark
                .as_ref()
                .is_some_and(|m| m.kill_switch && m.up.is_none())
        {
            detail.push_str("; traffic is blocked");
        }
        (RouteStatus::Error, Some(detail))
    } else if !renders {
        let what = if sources.is_empty() {
            "source"
        } else {
            "destination"
        };
        let detail = waits
            .first()
            .cloned()
            .unwrap_or_else(|| format!("no {what} is available"));
        (RouteStatus::Waiting, Some(detail))
    } else if let Some(down) = target_down {
        let tail = if s.kill_switch {
            "traffic is blocked"
        } else {
            "using normal routing"
        };
        (RouteStatus::Waiting, Some(format!("{down}; {tail}")))
    } else {
        (RouteStatus::Active, waits.first().cloned())
    };
    let planned = PlannedStatus {
        id: route.id,
        status,
        detail,
        rendered: renders,
    };
    let resolved = renders.then(|| Resolved {
        id: route.id,
        pos,
        this_pi,
        sources,
        dests,
        dns: s
            .dns
            .filter(|_| s.has_internet() && !matches!(s.via, Via::Block)),
        mark,
    });
    (planned, resolved)
}

fn hex(v: u32) -> String {
    format!("{v:#06x}")
}

/// The anonymous set the Internet destination excludes.
fn internet_exclusions(snap: &Snapshot) -> String {
    let nets = minimize(
        snap.connected
            .iter()
            .copied()
            .chain(
                snap.hotspots
                    .values()
                    .filter(|h| h.enabled)
                    .map(|h| h.net()),
            )
            .chain(ALWAYS_EXCLUDED.iter().map(|(a, p)| Ipv4Net::new(*a, *p))),
    );
    let list: Vec<String> = nets.iter().map(Ipv4Net::to_string).collect();
    format!("{{ {} }}", list.join(", "))
}

fn src_expr(src: &SrcMatch) -> String {
    let mut parts = Vec::new();
    if let Some(iif) = &src.iif {
        parts.push(format!("iifname \"{iif}\""));
    }
    if let Some(net) = src.saddr {
        parts.push(format!("ip saddr {net}"));
    }
    parts.join(" ")
}

fn dst_expr(dst: DstMatch, exclusions: &str) -> String {
    match dst {
        DstMatch::Internet => format!("ip daddr != {exclusions}"),
        DstMatch::Net(net) => format!("ip daddr {net}"),
    }
}

/// Appends `line` (indented) to `out`; `writeln!` into a `String` can't fail.
fn line(out: &mut String, indent: usize, text: &str) {
    let _ = writeln!(out, "{:indent$}{text}", "");
}

fn chain(out: &mut String, name: &str, header: &str, rules: &[String]) {
    line(out, 2, &format!("chain {name} {{"));
    line(out, 4, header);
    for rule in rules {
        line(out, 4, rule);
    }
    line(out, 2, "}");
}

fn render_nft(resolved: &[Resolved], snap: &Snapshot) -> String {
    let mut out = String::new();
    line(&mut out, 0, &format!("table ip {NFT_TABLE}"));
    line(&mut out, 0, &format!("delete table ip {NFT_TABLE}"));
    if resolved.is_empty() {
        return out;
    }
    let exclusions = internet_exclusions(snap);
    let ct_mark = hex(CT_MARK);
    let vpn_mark = hex(VPN_SOCKET_MARK);
    let ours = format!("meta mark & {} == {}", hex(MARK_MASK), hex(MARK_BASE));
    let dns_match = "meta l4proto { tcp, udp } th dport 53";

    let mut dns_pre = Vec::new();
    let mut dns_out = Vec::new();
    let mut this_pi_dns_seen = false;
    let mut mark_pre = vec![
        "ct direction reply return".to_owned(),
        "fib daddr type local return".to_owned(),
    ];
    // Hotspot clients only ever match with their own subnet as source: a
    // packet entering a hotspot with a foreign source address (spoofed, or
    // a custom CIDR source meant for another network) is never marked.
    for (iface, hs) in snap.hotspots.iter().filter(|(_, h)| h.enabled) {
        mark_pre.push(format!(
            "iifname \"{iface}\" ip saddr != {} return",
            hs.net()
        ));
    }
    let mut mark_out = vec![
        "ct direction reply return".to_owned(),
        "fib daddr type local return".to_owned(),
        format!("meta mark {vpn_mark} return"),
    ];
    let mut guard = Vec::new();

    for r in resolved {
        // DNS redirection (only Internet routes with a DNS server).
        if let Some(dns) = r.dns {
            if r.this_pi {
                // Only the first This Pi DNS route decides, and only while
                // its target is up: with the tunnel down the Pi's resolver
                // keeps using its own (LAN) servers, which the Internet
                // destination excludes, so e.g. OpenVPN can still resolve a
                // hostname `remote` to bring the tunnel up.
                if !this_pi_dns_seen {
                    this_pi_dns_seen = true;
                    if r.mark.as_ref().is_some_and(|m| m.up.is_some()) {
                        dns_out.push(format!(
                            "meta mark != {vpn_mark} ip daddr != 127.0.0.0/8 fib daddr type != local {dns_match} dnat to {dns}"
                        ));
                    }
                }
            } else {
                for src in &r.sources {
                    if let (Some(gw), Some(_)) = (src.hotspot_gw, &src.iif) {
                        dns_pre.push(format!(
                            "{} ip daddr {gw} {dns_match} dnat to {dns}",
                            src_expr(src)
                        ));
                    }
                }
            }
        }

        let verdict = match &r.mark {
            Some(_) => format!(
                "meta mark set {} ct mark set {ct_mark} return",
                hex(route_mark(r.id))
            ),
            None => "drop".to_owned(),
        };
        let chain = if r.this_pi {
            &mut mark_out
        } else {
            &mut mark_pre
        };
        for src in &r.sources {
            for dst in &r.dests {
                let mut parts = Vec::new();
                let s = src_expr(src);
                if !s.is_empty() {
                    parts.push(s);
                }
                parts.push(dst_expr(*dst, &exclusions));
                parts.push(verdict.clone());
                chain.push(parts.join(" "));
            }
        }

        if let Some(m) = &r.mark
            && m.kill_switch
        {
            guard.push(format!(
                "meta mark {} oifname != \"{}\" drop",
                hex(route_mark(r.id)),
                m.dev
            ));
        }
    }

    line(&mut out, 0, &format!("table ip {NFT_TABLE} {{"));
    chain(
        &mut out,
        "rt_dns_pre",
        "type nat hook prerouting priority -100; policy accept;",
        &dns_pre,
    );
    chain(
        &mut out,
        "rt_dns_out",
        "type nat hook output priority -100; policy accept;",
        &dns_out,
    );
    chain(
        &mut out,
        "rt_mark_pre",
        "type filter hook prerouting priority -90; policy accept;",
        &mark_pre,
    );
    chain(
        &mut out,
        "rt_mark_out",
        "type route hook output priority -90; policy accept;",
        &mark_out,
    );
    chain(
        &mut out,
        "rt_forward",
        "type filter hook forward priority -160; policy accept;",
        &[format!("{ours} ct mark set {ct_mark} accept")],
    );
    chain(
        &mut out,
        "rt_postnat",
        "type nat hook postrouting priority 100; policy accept;",
        &[format!("{ours} oifname != \"lo\" masquerade")],
    );
    chain(
        &mut out,
        "rt_guard",
        "type filter hook postrouting priority 0; policy accept;",
        &guard,
    );
    line(&mut out, 0, "}");
    out
}

fn render_ip(resolved: &[Resolved]) -> String {
    let mut out = String::new();
    let placeholder = format!("unreachable default metric {UNREACHABLE_METRIC}");
    for pos in 0..usize::from(MAX_ROUTES) {
        line(
            &mut out,
            0,
            &format!("rule flush priority {}", route_priority(pos)),
        );
    }
    for id in 1..=MAX_ROUTES {
        let t = route_table(id);
        line(
            &mut out,
            0,
            &format!("route replace {placeholder} table {t}"),
        );
        line(&mut out, 0, &format!("route flush table {t}"));
        line(
            &mut out,
            0,
            &format!("route replace {placeholder} table {t}"),
        );
        line(&mut out, 0, &format!("route del {placeholder} table {t}"));
    }
    let mut seen = BTreeSet::new();
    for r in resolved {
        let Some(m) = &r.mark else {
            continue;
        };
        if !seen.insert(r.id) {
            continue;
        }
        let t = route_table(r.id);
        match &m.up {
            Some(TargetRoutes::Vpn { dev }) => {
                line(
                    &mut out,
                    0,
                    &format!("route replace default dev {dev} table {t}"),
                );
            }
            Some(TargetRoutes::Iface { dev, gw, net }) => match (gw, net) {
                (Some(gw), net) => {
                    if let Some(net) = net {
                        line(
                            &mut out,
                            0,
                            &format!("route replace {net} dev {dev} scope link table {t}"),
                        );
                    }
                    line(
                        &mut out,
                        0,
                        &format!("route replace default via {gw} dev {dev} table {t}"),
                    );
                }
                (None, _) => {
                    line(
                        &mut out,
                        0,
                        &format!("route replace default dev {dev} table {t}"),
                    );
                }
            },
            None => {}
        }
        if m.kill_switch {
            line(
                &mut out,
                0,
                &format!("route replace {placeholder} table {t}"),
            );
        }
        line(
            &mut out,
            0,
            &format!(
                "rule add priority {} fwmark {}/{} lookup {t}",
                route_priority(r.pos),
                hex(route_mark(r.id)),
                hex(RULE_MARK_MASK)
            ),
        );
    }
    out
}
