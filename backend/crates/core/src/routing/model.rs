//! Route types, request/response types and validation.
//!
//! Requests ([`RouteRequest`] with [`SourceSpec`], [`DestinationSpec`],
//! [`ViaSpec`]) carry raw strings; [`RouteRequest::validate`] parses them
//! into the validated [`RouteSettings`] (with [`Source`], [`Destination`],
//! [`Via`], [`IfaceName`], [`Ipv4Net`]). Only validated values are stored
//! and rendered.

use std::collections::BTreeSet;
use std::fmt;
use std::net::Ipv4Addr;
use std::str::FromStr;

use serde::{Deserialize, Deserializer, Serialize, Serializer};

use super::{MAX_DESTINATIONS, MAX_SOURCES, NAME_MAX_CHARS};
use crate::vpn::MAX_CONFIGS as MAX_VPN_ID;
use crate::wifi::validate_iface_name;
use crate::{Error, Result};

fn invalid(msg: impl Into<String>) -> Error {
    Error::InvalidInput(msg.into())
}

// ---------------------------------------------------------------------------
// Ipv4Net
// ---------------------------------------------------------------------------

/// An IPv4 network: a network address (host bits cleared) and a prefix
/// length 0–32. Displays and serializes as `a.b.c.d/n`.
#[derive(Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub struct Ipv4Net {
    addr: Ipv4Addr,
    prefix: u8,
}

impl Ipv4Net {
    /// The network of `addr` with `prefix` bits (host bits are cleared).
    /// `prefix` is clamped to 32.
    pub fn new(addr: Ipv4Addr, prefix: u8) -> Self {
        let prefix = prefix.min(32);
        Self {
            addr: Ipv4Addr::from(u32::from(addr) & Self::mask_bits(prefix)),
            prefix,
        }
    }

    /// The network of `addr` with netmask `mask` (prefix = number of set
    /// bits, so a non-contiguous mask counts its ones).
    pub fn from_netmask(addr: Ipv4Addr, mask: Ipv4Addr) -> Self {
        Self::new(addr, u32::from(mask).count_ones() as u8)
    }

    fn mask_bits(prefix: u8) -> u32 {
        if prefix == 0 {
            0
        } else {
            u32::MAX << (32 - u32::from(prefix))
        }
    }

    /// The network address.
    pub fn addr(self) -> Ipv4Addr {
        self.addr
    }

    /// The prefix length.
    pub fn prefix(self) -> u8 {
        self.prefix
    }

    /// Whether `other` lies completely inside `self`.
    pub fn contains_net(self, other: Ipv4Net) -> bool {
        other.prefix >= self.prefix
            && u32::from(other.addr) & Self::mask_bits(self.prefix) == u32::from(self.addr)
    }

    /// Parses user input: `a.b.c.d` (a /32) or `a.b.c.d/n` with `n` 1–32
    /// (decimal digits only). The result is normalized to its network
    /// address. `/0` is rejected ("use Internet").
    ///
    /// Errors: [`Error::InvalidInput`].
    pub fn parse_cidr(s: &str) -> Result<Self> {
        let bad = || invalid(format!("invalid IPv4 address or CIDR: {}", shorten(s)));
        let (addr, prefix) = match s.split_once('/') {
            Some((addr, prefix)) => {
                if prefix.is_empty()
                    || prefix.len() > 2
                    || !prefix.bytes().all(|b| b.is_ascii_digit())
                {
                    return Err(bad());
                }
                let prefix: u8 = prefix.parse().map_err(|_| bad())?;
                (addr, prefix)
            }
            None => (s, 32),
        };
        if prefix > 32 {
            return Err(bad());
        }
        if prefix == 0 {
            return Err(invalid(
                "a /0 network is not allowed; use the Internet destination",
            ));
        }
        let addr = Ipv4Addr::from_str(addr).map_err(|_| bad())?;
        Ok(Self::new(addr, prefix))
    }
}

/// At most 40 characters of user input for error messages, control
/// characters replaced.
fn shorten(s: &str) -> String {
    s.chars()
        .take(40)
        .map(|c| if c.is_control() { '?' } else { c })
        .collect()
}

impl fmt::Display for Ipv4Net {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}/{}", self.addr, self.prefix)
    }
}

impl fmt::Debug for Ipv4Net {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "Ipv4Net({self})")
    }
}

impl Serialize for Ipv4Net {
    fn serialize<S: Serializer>(&self, s: S) -> std::result::Result<S::Ok, S::Error> {
        s.collect_str(self)
    }
}

impl<'de> Deserialize<'de> for Ipv4Net {
    /// Same rules as [`Ipv4Net::parse_cidr`].
    fn deserialize<D: Deserializer<'de>>(d: D) -> std::result::Result<Self, D::Error> {
        let s = String::deserialize(d)?;
        Ipv4Net::parse_cidr(&s).map_err(|_| serde::de::Error::custom("invalid CIDR"))
    }
}

/// Removes duplicates and networks contained in another one, so the result
/// can be an nftables interval set (no overlaps). Sorted.
pub(crate) fn minimize(nets: impl IntoIterator<Item = Ipv4Net>) -> Vec<Ipv4Net> {
    // Sorted by address, then prefix: a containing net comes before the nets
    // it contains.
    let all: BTreeSet<Ipv4Net> = nets.into_iter().collect();
    let mut out: Vec<Ipv4Net> = Vec::with_capacity(all.len());
    for net in all {
        if !out.iter().any(|kept| kept.contains_net(net)) {
            out.retain(|kept| !net.contains_net(*kept));
            out.push(net);
        }
    }
    out
}

// ---------------------------------------------------------------------------
// IfaceName
// ---------------------------------------------------------------------------

/// A validated interface name (see [`validate_iface_name`]), safe to quote
/// in an nftables ruleset or pass as an `ip` argument.
#[derive(Clone, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub struct IfaceName(String);

impl IfaceName {
    /// Errors: [`Error::InvalidInput`].
    pub fn new(name: impl Into<String>) -> Result<Self> {
        let name = name.into();
        validate_iface_name(&name)?;
        Ok(Self(name))
    }

    pub fn as_str(&self) -> &str {
        &self.0
    }
}

impl fmt::Display for IfaceName {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.0)
    }
}

impl fmt::Debug for IfaceName {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "IfaceName({})", self.0)
    }
}

impl Serialize for IfaceName {
    fn serialize<S: Serializer>(&self, s: S) -> std::result::Result<S::Ok, S::Error> {
        s.serialize_str(&self.0)
    }
}

impl<'de> Deserialize<'de> for IfaceName {
    fn deserialize<D: Deserializer<'de>>(d: D) -> std::result::Result<Self, D::Error> {
        let s = String::deserialize(d)?;
        IfaceName::new(s).map_err(|_| serde::de::Error::custom("invalid interface name"))
    }
}

// ---------------------------------------------------------------------------
// Validated route parts
// ---------------------------------------------------------------------------

/// Where matched traffic comes from. JSON: `{"type":"this_pi"}` |
/// `{"type":"all_hotspots"}` | `{"type":"hotspot","iface"}` |
/// `{"type":"local_network","iface"}` | `{"type":"cidr","cidr"}`.
#[derive(Debug, Clone, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum Source {
    /// Traffic the Pi itself creates.
    ThisPi,
    /// Clients of every enabled hotspot.
    AllHotspots,
    /// Clients of the hotspot on `iface`.
    Hotspot { iface: IfaceName },
    /// Devices on `iface`'s subnet that use the Pi as their gateway.
    LocalNetwork { iface: IfaceName },
    /// Custom addresses (forwarded traffic).
    Cidr { cidr: Ipv4Net },
}

/// Where matched traffic goes. JSON: `{"type":"internet"}` |
/// `{"type":"local_network","iface"}` | `{"type":"cidr","cidr"}`.
///
/// There is no hotspot destination: NetworkManager's shared mode rejects
/// every new flow into a hotspot interface in its own nftables table, and
/// that verdict is final, so hotspot clients can't be reached from other
/// networks whatever a route says.
#[derive(Debug, Clone, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum Destination {
    /// Any IPv4 address except the Pi's connected subnets, 127/8,
    /// multicast and the limited broadcast address.
    Internet,
    LocalNetwork {
        iface: IfaceName,
    },
    Cidr {
        cidr: Ipv4Net,
    },
}

/// How matched traffic leaves. JSON: `{"type":"vpn","id"}` |
/// `{"type":"interface","iface"}` | `{"type":"block"}`.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum Via {
    /// Through the tunnel `rvpn<id>` (id 1–16).
    Vpn { id: u8 },
    /// Through an uplink interface (its gateway). Never `rvpn*`.
    Interface { iface: IfaceName },
    /// Dropped.
    Block,
}

/// The validated, user-editable part of a route.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RouteSettings {
    pub name: String,
    pub enabled: bool,
    pub sources: Vec<Source>,
    pub destinations: Vec<Destination>,
    pub via: Via,
    pub kill_switch: bool,
    pub dns: Option<Ipv4Addr>,
}

/// A stored route: id 1–[`super::MAX_ROUTES`] plus its settings. JSON (in
/// `routes.json`): the settings flattened with `"id"`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RouteConfig {
    pub id: u8,
    #[serde(flatten)]
    pub settings: RouteSettings,
}

impl RouteSettings {
    /// Checks every rule of a route on its own (not the name's uniqueness):
    /// see [`RouteRequest::validate`]. Used for stored routes too.
    pub(crate) fn check(&self) -> Result<()> {
        validate_name(&self.name)?;
        if self.sources.is_empty() || self.sources.len() > MAX_SOURCES {
            return Err(invalid(format!("a route needs 1-{MAX_SOURCES} sources")));
        }
        if self.destinations.is_empty() || self.destinations.len() > MAX_DESTINATIONS {
            return Err(invalid(format!(
                "a route needs 1-{MAX_DESTINATIONS} destinations"
            )));
        }
        let unique: BTreeSet<&Source> = self.sources.iter().collect();
        if unique.len() != self.sources.len() {
            return Err(invalid("sources must not contain duplicates"));
        }
        let unique: BTreeSet<&Destination> = self.destinations.iter().collect();
        if unique.len() != self.destinations.len() {
            return Err(invalid("destinations must not contain duplicates"));
        }
        if self.sources.contains(&Source::ThisPi) && self.sources.len() > 1 {
            return Err(invalid(
                "\"This Pi\" can't be combined with other sources; create a second route",
            ));
        }
        match &self.via {
            Via::Vpn { id } if !(1..=MAX_VPN_ID).contains(id) => {
                return Err(invalid(format!("VPN id must be 1-{MAX_VPN_ID}")));
            }
            Via::Interface { iface } if iface.as_str().starts_with("rvpn") => {
                return Err(invalid(
                    "a VPN tunnel can't be an interface target; choose the VPN instead",
                ));
            }
            _ => {}
        }
        if let Some(dns) = self.dns {
            validate_dns(dns)?;
        }
        Ok(())
    }

    /// Whether the route has the Internet destination.
    pub fn has_internet(&self) -> bool {
        self.destinations.contains(&Destination::Internet)
    }
}

/// Name: 1–[`NAME_MAX_CHARS`] characters, no control characters, no
/// leading/trailing whitespace.
pub fn validate_name(name: &str) -> Result<()> {
    let len = name.chars().count();
    if len == 0 || len > NAME_MAX_CHARS || name.trim() != name {
        return Err(invalid(format!(
            "name must be 1-{NAME_MAX_CHARS} characters without leading or trailing spaces"
        )));
    }
    if name.chars().any(char::is_control) {
        return Err(invalid("name must not contain control characters"));
    }
    Ok(())
}

/// DNS server: a unicast IPv4 address that is not `0.0.0.0`, the broadcast
/// address, multicast or in 127/8.
pub fn validate_dns(dns: Ipv4Addr) -> Result<()> {
    if dns.is_unspecified() || dns.is_broadcast() || dns.is_loopback() || dns.is_multicast() {
        return Err(invalid(
            "DNS server must be a unicast IPv4 address (not 0.0.0.0, 127.x, multicast or broadcast)",
        ));
    }
    Ok(())
}

// ---------------------------------------------------------------------------
// Requests
// ---------------------------------------------------------------------------

/// A source as sent by the client (unvalidated).
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum SourceSpec {
    ThisPi,
    AllHotspots,
    Hotspot { iface: String },
    LocalNetwork { iface: String },
    Cidr { cidr: String },
}

/// A destination as sent by the client (unvalidated). `Hotspot` is only
/// parsed so [`RouteRequest::validate`] can reject it with a clear message
/// (see [`Destination`]).
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum DestinationSpec {
    Internet,
    Hotspot {
        #[serde(default)]
        iface: String,
    },
    LocalNetwork {
        iface: String,
    },
    Cidr {
        cidr: String,
    },
}

/// A target as sent by the client (unvalidated).
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum ViaSpec {
    Vpn { id: u8 },
    Interface { iface: String },
    Block,
}

/// Message of the [`Error::InvalidInput`] for a hotspot destination.
pub const HOTSPOT_DESTINATION: &str =
    "hotspot clients can't be reached from other networks; a hotspot can't be a destination";

fn default_true() -> bool {
    true
}

/// Body of `POST /routes` and `PUT /routes/{id}`:
/// `{"name","enabled"?:true,"sources":[…],"destinations":[…],"via":{…},
/// "kill_switch"?:true,"dns"?:string|null}`. Unknown fields (e.g. `id`,
/// `status`) are ignored. Turn it into [`RouteSettings`] with
/// [`Self::validate`].
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
pub struct RouteRequest {
    pub name: String,
    #[serde(default = "default_true")]
    pub enabled: bool,
    pub sources: Vec<SourceSpec>,
    pub destinations: Vec<DestinationSpec>,
    pub via: ViaSpec,
    #[serde(default = "default_true")]
    pub kill_switch: bool,
    #[serde(default)]
    pub dns: Option<String>,
}

impl RouteRequest {
    /// Validates the request:
    /// - name: 1–64 characters, no control characters, no surrounding
    ///   spaces (uniqueness is checked by the store);
    /// - 1–8 sources and 1–8 destinations, no duplicates (after CIDR
    ///   normalization); `this_pi` not mixed with other sources;
    /// - no hotspot destination ([`HOTSPOT_DESTINATION`]);
    /// - interface names valid; interface targets not `rvpn*`;
    /// - CIDRs `a.b.c.d` or `a.b.c.d/1-32`, normalized; `/0` rejected;
    /// - VPN id 1–16 (existence is checked at reconcile time);
    /// - `dns`: unicast IPv4, not 0.0.0.0, broadcast, multicast or 127/8.
    ///
    /// Errors: [`Error::InvalidInput`].
    pub fn validate(self) -> Result<RouteSettings> {
        if self.sources.len() > MAX_SOURCES {
            return Err(invalid(format!("a route needs 1-{MAX_SOURCES} sources")));
        }
        if self.destinations.len() > MAX_DESTINATIONS {
            return Err(invalid(format!(
                "a route needs 1-{MAX_DESTINATIONS} destinations"
            )));
        }
        let sources = self
            .sources
            .into_iter()
            .map(|s| {
                Ok(match s {
                    SourceSpec::ThisPi => Source::ThisPi,
                    SourceSpec::AllHotspots => Source::AllHotspots,
                    SourceSpec::Hotspot { iface } => Source::Hotspot {
                        iface: IfaceName::new(iface)?,
                    },
                    SourceSpec::LocalNetwork { iface } => Source::LocalNetwork {
                        iface: IfaceName::new(iface)?,
                    },
                    SourceSpec::Cidr { cidr } => Source::Cidr {
                        cidr: Ipv4Net::parse_cidr(&cidr)?,
                    },
                })
            })
            .collect::<Result<Vec<_>>>()?;
        let destinations = self
            .destinations
            .into_iter()
            .map(|d| {
                Ok(match d {
                    DestinationSpec::Internet => Destination::Internet,
                    DestinationSpec::Hotspot { .. } => {
                        return Err(invalid(HOTSPOT_DESTINATION));
                    }
                    DestinationSpec::LocalNetwork { iface } => Destination::LocalNetwork {
                        iface: IfaceName::new(iface)?,
                    },
                    DestinationSpec::Cidr { cidr } => Destination::Cidr {
                        cidr: Ipv4Net::parse_cidr(&cidr)?,
                    },
                })
            })
            .collect::<Result<Vec<_>>>()?;
        let via = match self.via {
            ViaSpec::Vpn { id } => Via::Vpn { id },
            ViaSpec::Interface { iface } => Via::Interface {
                iface: IfaceName::new(iface)?,
            },
            ViaSpec::Block => Via::Block,
        };
        let dns = match self.dns {
            None => None,
            Some(s) => Some(
                Ipv4Addr::from_str(&s)
                    .map_err(|_| invalid(format!("invalid DNS server address: {}", shorten(&s))))?,
            ),
        };
        let settings = RouteSettings {
            name: self.name,
            enabled: self.enabled,
            sources,
            destinations,
            via,
            kill_switch: self.kill_switch,
            dns,
        };
        settings.check()?;
        Ok(settings)
    }
}

/// Body of `PUT /routes/order`: `{"ids":[3,1,2]}`, a permutation of all
/// route ids.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
pub struct ReorderRequest {
    pub ids: Vec<u8>,
}

// ---------------------------------------------------------------------------
// Responses
// ---------------------------------------------------------------------------

/// Live status of a route. JSON: `"active"` | `"disabled"` | `"waiting"` |
/// `"error"`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum RouteStatus {
    /// Rules are loaded and the target is up (or it's a Block route).
    Active,
    Disabled,
    /// The target is down, or no source/destination can be resolved now.
    Waiting,
    /// A referenced VPN or hotspot is missing, the tools are missing, or
    /// loading the rules failed.
    Error,
}

/// A route as returned to clients: `{"id","name","enabled","sources",
/// "destinations","via","kill_switch","dns":string|null,"status",
/// "detail":string|null}`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Route {
    pub id: u8,
    pub name: String,
    pub enabled: bool,
    pub sources: Vec<Source>,
    pub destinations: Vec<Destination>,
    pub via: Via,
    pub kill_switch: bool,
    pub dns: Option<Ipv4Addr>,
    pub status: RouteStatus,
    pub detail: Option<String>,
}

impl Route {
    pub(crate) fn from_config(c: RouteConfig, status: RouteStatus, detail: Option<String>) -> Self {
        let RouteConfig { id, settings } = c;
        Self {
            id,
            name: settings.name,
            enabled: settings.enabled,
            sources: settings.sources,
            destinations: settings.destinations,
            via: settings.via,
            kill_switch: settings.kill_switch,
            dns: settings.dns,
            status,
            detail,
        }
    }
}

/// Response of `GET /routes`: `{"available":bool,"routes":[…]}` (list
/// order = rule order). `available`: `ip`, `nft` and `sysctl` are
/// installed.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct RouteList {
    pub available: bool,
    pub routes: Vec<Route>,
}
