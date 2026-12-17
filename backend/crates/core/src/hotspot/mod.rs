//! Wi-Fi hotspot (access point) on a *free* interface.
//!
//! - Types and validation: [`HotspotSettings`] (SSID, WPA2 password, [`Band`],
//!   hidden flag), [`MacAddr`], the [`Hotspot`] and [`Client`] views.
//! - [`HotspotStore`] persists the config per interface (see
//!   [`store`](self::store)).
//! - [`HotspotBackend`] is the port to the network stack (NetworkManager,
//!   wpa_supplicant, dnsmasq leases, nftables through systemd on the Pi);
//!   [`HotspotService`] combines both with the [`WifiService`].
//! - [`render_firewall`] and [`parse_leases`] are pure functions.
//!
//! Isolation: hotspot clients get their own subnet `10.42.k.0/24` and may
//! reach only the Pi. The nftables ruleset drops all forwarding from and to
//! hotspot interfaces (except flows a policy route allowed, see
//! [`crate::routing`]) and all traffic from blocked MACs. The firewall is
//! applied before a hotspot is activated and removed only after it is
//! deactivated.
//!
//! While a hotspot is enabled, its interface stays free and
//! [`WifiService::free`], [`WifiService::unfree`] and
//! [`WifiService::start_connect`] fail with
//! `Error::Conflict(`[`HOTSPOT_ON`]`)`.
//!
//! This module has no HTTP, D-Bus or async-runtime dependency.

mod firewall;
mod leases;
mod store;

use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::fmt;
use std::net::Ipv4Addr;
use std::path::{Path, PathBuf};
use std::str::FromStr;
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::{SystemTime, UNIX_EPOCH};

use serde::{Deserialize, Deserializer, Serialize, Serializer};

pub use self::firewall::{FIREWALL_TABLE, render_firewall};
pub use self::leases::{Lease, parse_leases};
pub use self::store::{CONFIG_FILE, FIREWALL_FILE, HotspotConfig, HotspotStore};
pub use crate::fsutil::LoadWarning;
pub use crate::wifi::{BoxFuture, HOTSPOT_ON};

use self::leases::merge_clients;
use crate::reset::{CategoryResult, Outcome, ResetCategory};
use crate::wifi::{InterfaceKind, Password, WifiService, validate_iface_name, validate_ssid};
use crate::{Error, Result};

/// Max blocked client MACs per hotspot.
pub const MAX_BLOCKED: usize = 64;
/// Range of the subnet index `k` (`10.42.k.0/24`).
pub const SUBNET_MIN: u8 = 1;
pub const SUBNET_MAX: u8 = 254;
/// Prefix length of every hotspot subnet.
pub const SUBNET_PREFIX: u8 = 24;
/// Message of the [`Error::Conflict`] returned by [`HotspotService::enable`]
/// when the interface isn't free. Clients match on this exact phrase.
pub const NOT_FREE: &str = "interface is not free";
/// systemd transient unit that loads the firewall (`nft -f <file>`).
pub const FIREWALL_UNIT: &str = "rpi-netmgr-hotspot-fw.service";
/// The nftables binary whose presence [`HotspotBackend::firewall_available`]
/// checks.
pub const NFT_PATH: &str = "/usr/sbin/nft";
/// Directory of NetworkManager's dnsmasq lease files.
pub const LEASES_DIR: &str = "/var/lib/NetworkManager";
/// Max bytes a backend reads from a lease file.
pub const LEASES_MAX_BYTES: u64 = 64 * 1024;

/// NetworkManager profile id of the hotspot on `iface`:
/// `rpi-netmgr-hotspot-<iface>`. `iface` must be validated.
pub fn profile_id(iface: &str) -> String {
    format!("rpi-netmgr-hotspot-{iface}")
}

/// dnsmasq lease file of `iface`:
/// `/var/lib/NetworkManager/dnsmasq-<iface>.leases`.
///
/// Errors: [`Error::InvalidInput`] for an invalid interface name.
pub fn lease_file(iface: &str) -> Result<PathBuf> {
    validate_iface_name(iface)?;
    Ok(Path::new(LEASES_DIR).join(format!("dnsmasq-{iface}.leases")))
}

/// Gateway (the Pi's address) of subnet index `k`: `10.42.k.1`.
pub fn gateway(k: u8) -> Ipv4Addr {
    Ipv4Addr::new(10, 42, k, 1)
}

/// Subnet of index `k` in CIDR notation: `10.42.k.0/24`.
pub fn subnet_cidr(k: u8) -> String {
    format!("10.42.{k}.0/{SUBNET_PREFIX}")
}

// ---------------------------------------------------------------------------
// Types and validation
// ---------------------------------------------------------------------------

/// Wi-Fi band of the access point. JSON: `"2.4"` | `"5"`. Default 2.4 GHz.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default, Serialize, Deserialize)]
pub enum Band {
    #[default]
    #[serde(rename = "2.4")]
    Ghz2_4,
    #[serde(rename = "5")]
    Ghz5,
}

impl Band {
    /// NetworkManager's `802-11-wireless.band` value: `"bg"` | `"a"`.
    pub fn nm_band(self) -> &'static str {
        match self {
            Self::Ghz2_4 => "bg",
            Self::Ghz5 => "a",
        }
    }
}

/// A MAC address. Parses `aa:bb:cc:dd:ee:ff` or `aa-bb-cc-dd-ee-ff` in
/// either case (one separator style throughout); displays and serializes
/// lowercase with colons. Ordered by bytes.
#[derive(Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub struct MacAddr([u8; 6]);

impl MacAddr {
    pub const fn new(bytes: [u8; 6]) -> Self {
        Self(bytes)
    }

    pub const fn octets(self) -> [u8; 6] {
        self.0
    }
}

impl FromStr for MacAddr {
    type Err = Error;

    /// Errors: [`Error::InvalidInput`] (`"invalid MAC address"`).
    fn from_str(s: &str) -> Result<Self> {
        let invalid = || Error::InvalidInput("invalid MAC address".into());
        let bytes = s.as_bytes();
        if bytes.len() != 17 {
            return Err(invalid());
        }
        let sep = bytes[2];
        if sep != b':' && sep != b'-' {
            return Err(invalid());
        }
        let mut out = [0u8; 6];
        for (i, byte) in out.iter_mut().enumerate() {
            let at = i * 3;
            if i > 0 && bytes[at - 1] != sep {
                return Err(invalid());
            }
            let hex = |b: u8| (b as char).to_digit(16).ok_or_else(invalid);
            *byte = (hex(bytes[at])? * 16 + hex(bytes[at + 1])?) as u8;
        }
        Ok(Self(out))
    }
}

impl fmt::Display for MacAddr {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let [a, b, c, d, e, g] = self.0;
        write!(f, "{a:02x}:{b:02x}:{c:02x}:{d:02x}:{e:02x}:{g:02x}")
    }
}

impl fmt::Debug for MacAddr {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "MacAddr({self})")
    }
}

impl Serialize for MacAddr {
    fn serialize<S: Serializer>(&self, s: S) -> std::result::Result<S::Ok, S::Error> {
        s.collect_str(self)
    }
}

impl<'de> Deserialize<'de> for MacAddr {
    fn deserialize<D: Deserializer<'de>>(d: D) -> std::result::Result<Self, D::Error> {
        let s = String::deserialize(d)?;
        s.parse()
            .map_err(|_| serde::de::Error::custom("invalid MAC address"))
    }
}

/// Validated hotspot settings: SSID (1–32 bytes, no control characters),
/// WPA2 password (8–63 printable ASCII or 64 hex), band and hidden flag.
/// `Debug` redacts the password.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HotspotSettings {
    ssid: String,
    password: Password,
    band: Band,
    hidden: bool,
}

impl HotspotSettings {
    /// Validates the fields. Errors: [`Error::InvalidInput`]; the message
    /// never contains the password.
    pub fn new(ssid: String, password: String, band: Band, hidden: bool) -> Result<Self> {
        validate_ssid(&ssid)?;
        let password = Password::new(password)?;
        Ok(Self::from_parts(ssid, password, band, hidden))
    }

    /// From already validated parts.
    pub(crate) fn from_parts(ssid: String, password: Password, band: Band, hidden: bool) -> Self {
        Self {
            ssid,
            password,
            band,
            hidden,
        }
    }

    pub fn ssid(&self) -> &str {
        &self.ssid
    }

    pub fn password(&self) -> &Password {
        &self.password
    }

    pub fn band(&self) -> Band {
        self.band
    }

    pub fn hidden(&self) -> bool {
        self.hidden
    }
}

/// Body of `PUT /hotspot/{iface}`:
/// `{"ssid","password","band"?:"2.4"|"5","hidden"?:bool}` (band defaults to
/// `"2.4"`, hidden to `false`). Unvalidated; turn it into
/// [`HotspotSettings`] with [`Self::into_settings`]. `Debug` redacts the
/// password.
#[derive(Clone, PartialEq, Eq, Deserialize)]
pub struct HotspotRequest {
    pub ssid: String,
    pub password: String,
    #[serde(default)]
    pub band: Band,
    #[serde(default)]
    pub hidden: bool,
}

impl fmt::Debug for HotspotRequest {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("HotspotRequest")
            .field("ssid", &self.ssid)
            .field("password", &"<redacted>")
            .field("band", &self.band)
            .field("hidden", &self.hidden)
            .finish()
    }
}

impl HotspotRequest {
    /// Validates the request (see [`HotspotSettings::new`]).
    pub fn into_settings(self) -> Result<HotspotSettings> {
        HotspotSettings::new(self.ssid, self.password, self.band, self.hidden)
    }
}

/// What [`HotspotBackend::apply_profile`] writes to the AP profile.
/// `Debug` redacts the password.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HotspotProfile {
    pub ssid: String,
    /// WPA2-PSK (`psk`). Never log it or put it in an error.
    pub password: Password,
    pub band: Band,
    pub hidden: bool,
    /// The Pi's address on the hotspot (`ipv4.address-data`), `10.42.k.1`.
    pub address: Ipv4Addr,
    /// Prefix length of `address` (always [`SUBNET_PREFIX`]).
    pub prefix: u8,
}

impl HotspotProfile {
    fn from_config(c: &HotspotConfig) -> Self {
        Self {
            ssid: c.settings.ssid().to_owned(),
            password: c.settings.password().clone(),
            band: c.settings.band(),
            hidden: c.settings.hidden(),
            address: gateway(c.subnet),
            prefix: SUBNET_PREFIX,
        }
    }
}

/// Link state of the hotspot profile on an interface, as reported by the
/// backend.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum LinkState {
    /// Our profile isn't active or activating on the interface (also: the
    /// interface is absent, or another connection is active on it).
    Off,
    /// Our profile is activating.
    Starting,
    /// Our profile is activated.
    On,
}

/// Hotspot state shown to clients.
/// JSON: `"off"` | `"starting"` | `"on"` | `"failed"`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum HotspotState {
    Off,
    Starting,
    On,
    /// Enabled, but neither active nor activating.
    Failed,
}

impl HotspotState {
    /// Enabled: `On`→on, `Starting`→starting, `Off`→failed. Disabled: the
    /// link state as is (on/starting are transitional while deactivating).
    fn from_link(enabled: bool, link: LinkState) -> Self {
        match (enabled, link) {
            (_, LinkState::On) => Self::On,
            (_, LinkState::Starting) => Self::Starting,
            (true, LinkState::Off) => Self::Failed,
            (false, LinkState::Off) => Self::Off,
        }
    }
}

/// A configured hotspot with its live state. JSON:
/// `{"interface","ssid","password","band","hidden","enabled","state",
/// "error":string|null,"gateway":"10.42.k.1","subnet":"10.42.k.0/24",
/// "clients_connected":n}`.
///
/// `password` is serialized in clear (the owner sees it, like on a router
/// admin page); `Debug` redacts it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Hotspot {
    pub interface: String,
    pub ssid: String,
    #[serde(serialize_with = "serialize_password")]
    pub password: Password,
    pub band: Band,
    pub hidden: bool,
    pub enabled: bool,
    pub state: HotspotState,
    /// The last activation error, if any.
    pub error: Option<String>,
    pub gateway: Ipv4Addr,
    pub subnet: String,
    pub clients_connected: usize,
}

fn serialize_password<S: Serializer>(p: &Password, s: S) -> std::result::Result<S::Ok, S::Error> {
    s.serialize_str(p.expose())
}

/// Response of `GET /hotspot`: `{"firewall_available":bool,"hotspots":[…]}`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct HotspotList {
    pub firewall_available: bool,
    pub hotspots: Vec<Hotspot>,
}

/// A hotspot client. JSON:
/// `{"mac","ip":string|null,"hostname":string|null,"connected","blocked"}`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Client {
    pub mac: MacAddr,
    pub ip: Option<Ipv4Addr>,
    pub hostname: Option<String>,
    /// Currently associated with the access point.
    pub connected: bool,
    /// All IP traffic from this MAC is dropped.
    pub blocked: bool,
}

// ---------------------------------------------------------------------------
// Backend port
// ---------------------------------------------------------------------------

/// The network stack for hotspots (NetworkManager, wpa_supplicant, dnsmasq
/// lease files and nftables through systemd on the Pi).
///
/// Object-safe; use as `Arc<dyn HotspotBackend>`. Every `iface` is a
/// validated interface name ([`validate_iface_name`]); every other argument
/// is generated by [`HotspotService`]. Return [`Error::Unavailable`] when the
/// network stack (D-Bus, NetworkManager, systemd) isn't reachable. Never put
/// the PSK into an error or a log line.
pub trait HotspotBackend: Send + Sync {
    /// Creates or updates (in place, no duplicates) the AP profile
    /// [`profile_id`]`(iface)` bound to `iface` with exactly these settings:
    /// `connection` type `802-11-wireless`, `interface-name=iface`,
    /// `autoconnect=false`; `802-11-wireless` `mode=ap`, `ssid`,
    /// `band=`[`Band::nm_band`], `hidden`; `802-11-wireless-security`
    /// `key-mgmt=wpa-psk`, `psk`, `proto=[rsn]`, `pairwise=[ccmp]`,
    /// `group=[ccmp]`, `pmf=1`; `ipv4` `method=shared`,
    /// `address-data=[address/prefix]`; `ipv6` `method=disabled`.
    /// Doesn't activate it. If the profile is active, the new settings only
    /// take effect on the next [`Self::activate`].
    fn apply_profile<'a>(
        &'a self,
        iface: &'a str,
        profile: &'a HotspotProfile,
    ) -> BoxFuture<'a, Result<()>>;

    /// Starts activating the profile on `iface` (NetworkManager:
    /// `ActivateConnection` on the device) and returns without waiting for
    /// completion. Re-activates it if it is already active, so changed
    /// settings take effect. Errors: [`Error::NotFound`] if the profile or
    /// the device doesn't exist, [`Error::Command`] if the request is
    /// rejected, [`Error::Unavailable`].
    fn activate<'a>(&'a self, iface: &'a str) -> BoxFuture<'a, Result<()>>;

    /// Deactivates our profile on `iface` if it is active or activating.
    /// Does nothing (and succeeds) if it isn't, if another connection is
    /// active, or if the interface is absent. Idempotent.
    fn deactivate<'a>(&'a self, iface: &'a str) -> BoxFuture<'a, Result<()>>;

    /// Deletes the profile of `iface`. A missing profile is not an error.
    /// Idempotent.
    fn delete_profile<'a>(&'a self, iface: &'a str) -> BoxFuture<'a, Result<()>>;

    /// State of our profile on `iface`: [`LinkState::On`] (activated),
    /// [`LinkState::Starting`] (activating) or [`LinkState::Off`] (anything
    /// else, including an absent interface; not an error).
    fn link_state<'a>(&'a self, iface: &'a str) -> BoxFuture<'a, Result<LinkState>>;

    /// MACs of the stations associated with the AP on `iface`
    /// (wpa_supplicant `Stations`, falling back to `/proc/net/arp` entries
    /// on `iface` with flag `0x2`).
    ///
    /// [`HotspotService`] only calls it right after [`Self::link_state`]
    /// returned [`LinkState::On`], so implementations need not check the
    /// link state again.
    fn stations<'a>(&'a self, iface: &'a str) -> BoxFuture<'a, Result<Vec<MacAddr>>>;

    /// DHCP leases of `iface`: reads at most [`LEASES_MAX_BYTES`] of
    /// [`lease_file`]`(iface)` and parses them with [`parse_leases`]. A
    /// missing file means no leases.
    fn leases<'a>(&'a self, iface: &'a str) -> BoxFuture<'a, Result<Vec<Lease>>>;

    /// Loads the ruleset at `path` (`nft -f <path>`, as the transient
    /// oneshot unit [`FIREWALL_UNIT`]) and waits for the result. A failed
    /// load is an error.
    ///
    /// May be called concurrently: the implementation must run loads one at
    /// a time (e.g. behind an async mutex), and each load must read the
    /// file when it runs. The service rewrites the file before every call,
    /// so the last load always applies the latest ruleset.
    fn apply_firewall<'a>(&'a self, path: &'a Path) -> BoxFuture<'a, Result<()>>;

    /// Whether nftables is installed ([`NFT_PATH`] exists). Cheap and
    /// synchronous.
    fn firewall_available(&self) -> bool;

    /// Interfaces that have a saved profile named [`profile_id`]`(iface)`
    /// (`rpi-netmgr-hotspot-<iface>`), stored or not. Used by
    /// [`HotspotService::reset_all`] to delete leftovers; the service
    /// validates every name before using it.
    fn ap_profile_ifaces(&self) -> BoxFuture<'_, Result<Vec<String>>>;
}

// ---------------------------------------------------------------------------
// Service
// ---------------------------------------------------------------------------

/// Locks `m`, ignoring poisoning (every critical section leaves the data
/// consistent: the store only changes after a successful write).
fn lock<T>(m: &Mutex<T>) -> MutexGuard<'_, T> {
    m.lock().unwrap_or_else(|e| e.into_inner())
}

fn unix_now() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

/// Hotspot management on top of a [`HotspotBackend`], a [`HotspotStore`]
/// and the [`WifiService`].
///
/// Concurrency: per interface, a hotspot step (`configure`, `enable`,
/// `disable`, `delete`, `block`, `unblock`, a reconcile step) shares the
/// [`WifiService`]'s exclusive hold, so it excludes connects, free/unfree
/// and other hotspot steps; a request that hits a held interface fails with
/// [`Error::Busy`] (reconcile skips it). No mutex is held across an
/// `.await`.
///
/// Blocking I/O: mutations write `config.json` and `firewall.nft` (a few KiB)
/// with `fsync` inline.
pub struct HotspotService {
    backend: Arc<dyn HotspotBackend>,
    store: Mutex<HotspotStore>,
    wifi: Arc<WifiService>,
    /// Last activation error per interface.
    errors: Mutex<HashMap<String, String>>,
}

impl fmt::Debug for HotspotService {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("HotspotService")
            .field("store", &*lock(&self.store))
            .field("errors", &*lock(&self.errors))
            .finish_non_exhaustive()
    }
}

impl HotspotService {
    /// Creates the service and tells `wifi` which interfaces have an enabled
    /// hotspot. Call [`Self::reconcile`] afterwards (after
    /// [`WifiService::reconcile_free`]) to apply the stored state.
    pub fn new(
        backend: Arc<dyn HotspotBackend>,
        store: HotspotStore,
        wifi: Arc<WifiService>,
    ) -> Self {
        for iface in store.enabled_ifaces() {
            wifi.set_hotspot_on(&iface, true);
        }
        Self {
            backend,
            store: Mutex::new(store),
            wifi,
            errors: Mutex::default(),
        }
    }

    /// All configured hotspots (present interfaces or not) with their live
    /// state, sorted by interface, plus whether nftables is installed.
    /// Backend errors while reading the live state count as `Off` / no
    /// clients.
    pub async fn list(&self) -> Result<HotspotList> {
        let configs = lock(&self.store).configs();
        let mut hotspots = Vec::with_capacity(configs.len());
        for config in configs {
            hotspots.push(self.view(config).await);
        }
        Ok(HotspotList {
            firewall_available: self.backend.firewall_available(),
            hotspots,
        })
    }

    /// Subnet index and `enabled` of every configured hotspot, by interface
    /// (a read-only snapshot for [`crate::routing`]).
    pub fn subnets(&self) -> BTreeMap<String, crate::routing::HotspotSubnet> {
        lock(&self.store)
            .configs()
            .into_iter()
            .map(|c| {
                (
                    c.iface,
                    crate::routing::HotspotSubnet {
                        subnet: c.subnet,
                        enabled: c.enabled,
                    },
                )
            })
            .collect()
    }

    /// The hotspot of `iface`.
    ///
    /// Errors: [`Error::InvalidInput`] (name), [`Error::NotFound`] (not
    /// configured).
    pub async fn get(&self, iface: &str) -> Result<Hotspot> {
        validate_iface_name(iface)?;
        let config = self.config(iface)?;
        Ok(self.view(config).await)
    }

    /// Creates or replaces the settings of `iface` (a new config is disabled
    /// and gets the lowest unused subnet). If the hotspot is enabled and the
    /// interface is free, the profile is re-applied and re-activated. If it
    /// is enabled but the interface isn't free, only the config is saved:
    /// nothing is activated (that could take the interface away from its
    /// current use), and [`NOT_FREE`] is recorded in `error`, like
    /// [`Self::reconcile`] does.
    ///
    /// Checks, in order: name ([`Error::InvalidInput`]), Wi-Fi interface
    /// ([`Error::NotFound`]), not busy ([`Error::Busy`]). Further errors:
    /// [`Error::Conflict`] (no subnet left), [`Error::Command`] (write) and,
    /// for an enabled hotspot, backend errors from re-applying (the new
    /// config is saved then, and the error is recorded in `error`).
    pub async fn configure(&self, iface: &str, settings: HotspotSettings) -> Result<Hotspot> {
        self.wifi.ensure_wifi_iface(iface).await?;
        let _held = self.wifi.hold(iface, true)?;
        let config = lock(&self.store).upsert(iface, settings)?;
        if config.enabled {
            if self.wifi.is_free(iface) {
                self.bring_up(iface, &config).await?;
            } else {
                self.record_error(iface, NOT_FREE.to_owned());
            }
        }
        Ok(self.view(config).await)
    }

    /// Turns the hotspot of `iface` on: persists `enabled`, writes and
    /// applies the firewall, then applies the profile and starts activating
    /// it (the returned state is usually `starting`).
    ///
    /// Checks, in order:
    /// 1. name is valid, else [`Error::InvalidInput`];
    /// 2. `iface` is a Wi-Fi interface, else [`Error::NotFound`];
    /// 3. a config exists, else [`Error::NotFound`];
    /// 4. no other step holds `iface`, else [`Error::Busy`];
    /// 5. `iface` is free, else `Error::Conflict(`[`NOT_FREE`]`)`;
    /// 6. nftables is installed, else [`Error::Unavailable`].
    ///
    /// If a later step fails, the enable is rolled back (deactivated,
    /// `enabled` cleared, firewall re-applied, all best effort) and the
    /// error is returned: [`Error::Command`] (write) or backend errors.
    /// An activation error is also recorded in `error`.
    pub async fn enable(&self, iface: &str) -> Result<Hotspot> {
        self.wifi.ensure_wifi_iface(iface).await?;
        self.config(iface)?;
        let _held = self.wifi.hold(iface, true)?;
        if !self.wifi.is_free(iface) {
            return Err(Error::Conflict(NOT_FREE.into()));
        }
        if !self.backend.firewall_available() {
            return Err(Error::Unavailable(format!(
                "nftables is not installed ({NFT_PATH})"
            )));
        }
        let config = self.set_enabled(iface, true)?;
        if let Err(e) = self.sync_firewall().await {
            self.rollback_enable(iface, false).await;
            return Err(e);
        }
        if let Err(e) = self.bring_up(iface, &config).await {
            self.rollback_enable(iface, true).await;
            return Err(e);
        }
        Ok(self.view(config).await)
    }

    /// Turns the hotspot of `iface` off: deactivates it, persists
    /// `enabled=false` (the interface stays free), clears the recorded
    /// error, then re-applies the firewall. Idempotent.
    ///
    /// Errors: [`Error::InvalidInput`] (name), [`Error::NotFound`] (not
    /// configured), [`Error::Busy`], backend errors from `deactivate`
    /// (nothing changed then), [`Error::Command`] (write), firewall errors
    /// (the hotspot is already off then; calling again retries).
    pub async fn disable(&self, iface: &str) -> Result<Hotspot> {
        validate_iface_name(iface)?;
        self.config(iface)?;
        let _held = self.wifi.hold(iface, true)?;
        let config = self.take_down(iface).await?;
        Ok(self.view(config).await)
    }

    /// Disables the hotspot of `iface` (see [`Self::disable`]), then deletes
    /// its profile and its config.
    ///
    /// Errors: as [`Self::disable`], plus backend errors from
    /// `delete_profile` and [`Error::Command`] (write). Nothing after a
    /// failed step runs.
    pub async fn delete(&self, iface: &str) -> Result<()> {
        validate_iface_name(iface)?;
        self.config(iface)?;
        let _held = self.wifi.hold(iface, true)?;
        self.take_down(iface).await?;
        self.backend.delete_profile(iface).await?;
        lock(&self.store).remove(iface)?;
        lock(&self.errors).remove(iface);
        Ok(())
    }

    /// The clients of the hotspot on `iface`: associated stations ∪ leased ∪
    /// blocked MACs, one row per MAC, connected first, then by MAC. Stations
    /// are only read while the link state is [`LinkState::On`] (otherwise
    /// nothing is connected).
    ///
    /// Errors: [`Error::InvalidInput`] (name), [`Error::NotFound`] (not
    /// configured), backend errors from `link_state`/`stations`/`leases`.
    pub async fn clients(&self, iface: &str) -> Result<Vec<Client>> {
        validate_iface_name(iface)?;
        self.config(iface)?;
        let stations = if self.backend.link_state(iface).await? == LinkState::On {
            self.backend.stations(iface).await?
        } else {
            Vec::new()
        };
        let leases = self.backend.leases(iface).await?;
        // Re-read: the blocked set may have changed meanwhile.
        let config = self.config(iface)?;
        Ok(merge_clients(
            &stations,
            &leases,
            &config.blocked,
            unix_now(),
        ))
    }

    /// Blocks `mac` on the hotspot of `iface` (all IP traffic from it is
    /// dropped, DHCP included) and returns the client list. The firewall is
    /// re-applied if the hotspot is enabled. Idempotent.
    ///
    /// Errors: [`Error::InvalidInput`] (name), [`Error::NotFound`] (not
    /// configured), [`Error::Busy`], [`Error::Conflict`] when
    /// [`MAX_BLOCKED`] MACs are already blocked, [`Error::Command`]
    /// (write), firewall errors, and the errors of [`Self::clients`].
    pub async fn block(&self, iface: &str, mac: MacAddr) -> Result<Vec<Client>> {
        self.set_blocked(iface, mac, true).await
    }

    /// Unblocks `mac`; otherwise like [`Self::block`] (no limit error).
    pub async fn unblock(&self, iface: &str, mac: MacAddr) -> Result<Vec<Client>> {
        self.set_blocked(iface, mac, false).await
    }

    /// Applies the stored state (startup and periodically):
    ///
    /// 1. Without an enabled hotspot, does nothing (no backend call).
    /// 2. Writes and applies the firewall. If that fails, returns the error
    ///    without activating anything (no hotspot runs without isolation).
    /// 3. For each enabled hotspot whose interface is present, Wi-Fi, free,
    ///    not busy and in link state [`LinkState::Off`], applies the profile
    ///    and activates it, recording the result in `error`. Busy
    ///    interfaces are skipped silently. Absent ([`Error::NotFound`]) and
    ///    not free (`Error::Conflict(`[`NOT_FREE`]`)`) interfaces are never
    ///    touched and reported through the returned error.
    ///
    /// Every hotspot is attempted; the first error is returned for the
    /// caller to log.
    pub async fn reconcile(&self) -> Result<()> {
        let enabled = lock(&self.store).enabled_ifaces();
        if enabled.is_empty() {
            return Ok(());
        }
        self.sync_firewall().await?;
        let interfaces = self.wifi.raw_interfaces().await?;
        let mut first_err = None;
        for iface in enabled {
            let present = interfaces
                .iter()
                .any(|i| i.name == iface && i.kind == InterfaceKind::Wifi);
            if !present {
                first_err.get_or_insert(Error::NotFound(format!(
                    "hotspot on {iface}: Wi-Fi interface not present"
                )));
                continue;
            }
            let Ok(_held) = self.wifi.hold(&iface, true) else {
                continue;
            };
            // Re-read: it may have been disabled or deleted meanwhile.
            let Some(config) = lock(&self.store).get(&iface).filter(|c| c.enabled).cloned() else {
                continue;
            };
            if !self.wifi.is_free(&iface) {
                self.record_error(&iface, NOT_FREE.to_owned());
                first_err.get_or_insert(Error::Conflict(format!("hotspot on {iface}: {NOT_FREE}")));
                continue;
            }
            let result = async {
                if self.backend.link_state(&iface).await? == LinkState::Off {
                    self.bring_up(&iface, &config).await?;
                }
                Ok::<(), Error>(())
            }
            .await;
            if let Err(e) = result {
                first_err.get_or_insert(e);
            }
        }
        first_err.map_or(Ok(()), Err)
    }

    /// Reset step "hotspots", best effort:
    ///
    /// 1. every stored hotspot: deactivate, mark disabled, delete its
    ///    profile and its config (an interface held by another step is
    ///    skipped and reported);
    /// 2. every leftover `rpi-netmgr-hotspot-<iface>` profile
    ///    ([`HotspotBackend::ap_profile_ifaces`], names validated) is
    ///    deleted;
    /// 3. the firewall is rendered from what is left and loaded (with
    ///    nothing enabled the table is removed), unless nftables is missing.
    ///
    /// `removed` counts deleted hotspots plus deleted leftover profiles.
    /// No std mutex is held across an `.await`.
    pub async fn reset_all(&self) -> CategoryResult {
        let mut out = Outcome::default();
        let configs = lock(&self.store).configs();
        let mut handled = BTreeSet::new();
        for config in configs {
            let iface = config.iface;
            handled.insert(iface.clone());
            let Ok(_held) = self.wifi.hold(&iface, true) else {
                out.problem(format!("hotspot on {iface}: another operation is running"));
                continue;
            };
            if let Err(e) = self.backend.deactivate(&iface).await {
                // Deleting the profile below deactivates it as well.
                out.note(format!("hotspot on {iface}: could not deactivate: {e}"));
            }
            if let Err(e) = self.set_enabled(&iface, false) {
                out.problem(format!("hotspot on {iface}: {e}"));
            }
            lock(&self.errors).remove(&iface);
            if let Err(e) = self.backend.delete_profile(&iface).await {
                out.problem(format!(
                    "hotspot on {iface}: could not delete the profile: {e}"
                ));
                continue;
            }
            match lock(&self.store).remove(&iface) {
                Ok(_) => {
                    // The config is gone, so the interface no longer counts
                    // as having a hotspot (even if the write above failed).
                    self.wifi.set_hotspot_on(&iface, false);
                    out.removed_one();
                }
                Err(e) => out.problem(format!("hotspot on {iface}: {e}")),
            }
        }

        match self.backend.ap_profile_ifaces().await {
            Err(e) => out.problem(format!("could not list hotspot profiles: {e}")),
            Ok(ifaces) => {
                for iface in ifaces {
                    if handled.contains(&iface) {
                        continue;
                    }
                    if validate_iface_name(&iface).is_err() {
                        out.note("ignored a hotspot profile with an invalid interface name");
                        continue;
                    }
                    let Ok(_held) = self.wifi.hold(&iface, true) else {
                        out.problem(format!("profile on {iface}: another operation is running"));
                        continue;
                    };
                    match self.backend.delete_profile(&iface).await {
                        Ok(()) => out.removed_one(),
                        Err(e) => out.problem(format!(
                            "could not delete the leftover profile {}: {e}",
                            profile_id(&iface)
                        )),
                    }
                }
            }
        }

        match self.sync_firewall().await {
            Ok(()) if self.backend.firewall_available() => out.progressed = true,
            Ok(()) => out.note(format!(
                "nftables is not installed ({NFT_PATH}); no firewall to remove"
            )),
            Err(e) => out.problem(format!("could not remove the hotspot firewall: {e}")),
        }
        out.into_result(ResetCategory::Hotspots)
    }

    // -- helpers ------------------------------------------------------------

    /// A copy of the config of `iface`, else [`Error::NotFound`].
    fn config(&self, iface: &str) -> Result<HotspotConfig> {
        lock(&self.store)
            .get(iface)
            .cloned()
            .ok_or_else(|| Error::NotFound(format!("hotspot on {iface}")))
    }

    /// Persists `enabled` and mirrors it into the [`WifiService`] (only
    /// after a successful write). The caller holds `iface`.
    fn set_enabled(&self, iface: &str, enabled: bool) -> Result<HotspotConfig> {
        let config = lock(&self.store).set_enabled(iface, enabled)?;
        self.wifi.set_hotspot_on(iface, enabled);
        Ok(config)
    }

    /// Applies the profile and starts activating it; records the outcome
    /// in the error map (cleared on success).
    async fn bring_up(&self, iface: &str, config: &HotspotConfig) -> Result<()> {
        let profile = HotspotProfile::from_config(config);
        let result = async {
            self.backend.apply_profile(iface, &profile).await?;
            self.backend.activate(iface).await
        }
        .await;
        match &result {
            Ok(()) => {
                lock(&self.errors).remove(iface);
            }
            Err(e) => self.record_error(iface, e.to_string()),
        }
        result
    }

    /// Deactivate → persist `enabled=false` → clear error → firewall. The
    /// caller holds `iface`.
    async fn take_down(&self, iface: &str) -> Result<HotspotConfig> {
        self.backend.deactivate(iface).await?;
        let config = self.set_enabled(iface, false)?;
        lock(&self.errors).remove(iface);
        self.sync_firewall().await?;
        Ok(config)
    }

    /// Undoes a failed [`Self::enable`], best effort. The firewall is only
    /// relaxed if the deactivation succeeded (or wasn't needed), so a
    /// half-started AP stays isolated.
    async fn rollback_enable(&self, iface: &str, deactivate: bool) {
        let down = !deactivate || self.backend.deactivate(iface).await.is_ok();
        if self.set_enabled(iface, false).is_ok() && down {
            let _ = self.sync_firewall().await;
        }
    }

    async fn set_blocked(&self, iface: &str, mac: MacAddr, block: bool) -> Result<Vec<Client>> {
        validate_iface_name(iface)?;
        self.config(iface)?;
        {
            let _held = self.wifi.hold(iface, true)?;
            let before = self.config(iface)?;
            let config = lock(&self.store).set_blocked(iface, mac, block)?;
            if config.enabled && config.blocked != before.blocked {
                self.sync_firewall().await?;
            }
        }
        self.clients(iface).await
    }

    /// Renders the ruleset from the store and writes it (both under the
    /// store lock, so the file always reflects the latest store state; an
    /// unchanged ruleset isn't rewritten, see
    /// [`HotspotStore::write_firewall`]), then always loads it. Without nftables: an error if a hotspot is enabled,
    /// otherwise nothing to load (it was never loaded).
    async fn sync_firewall(&self) -> Result<()> {
        let (path, any_enabled) = {
            let mut store = lock(&self.store);
            let enabled = store.enabled_ifaces();
            let blocked = store.blocked();
            let content = render_firewall(&enabled, &blocked)?;
            (store.write_firewall(&content)?, !enabled.is_empty())
        };
        if !self.backend.firewall_available() {
            return if any_enabled {
                Err(Error::Unavailable(format!(
                    "nftables is not installed ({NFT_PATH})"
                )))
            } else {
                Ok(())
            };
        }
        self.backend.apply_firewall(&path).await
    }

    fn record_error(&self, iface: &str, message: String) {
        lock(&self.errors).insert(iface.to_owned(), message);
    }

    /// The config with its live state. Backend errors count as `Off` / no
    /// clients.
    async fn view(&self, config: HotspotConfig) -> Hotspot {
        let link = self
            .backend
            .link_state(&config.iface)
            .await
            .unwrap_or(LinkState::Off);
        let clients_connected = if link == LinkState::On {
            self.backend
                .stations(&config.iface)
                .await
                .map(|s| s.len())
                .unwrap_or(0)
        } else {
            0
        };
        let error = lock(&self.errors).get(&config.iface).cloned();
        let HotspotConfig {
            iface,
            settings,
            enabled,
            subnet,
            ..
        } = config;
        let HotspotSettings {
            ssid,
            password,
            band,
            hidden,
        } = settings;
        Hotspot {
            interface: iface,
            ssid,
            password,
            band,
            hidden,
            enabled,
            state: HotspotState::from_link(enabled, link),
            error,
            gateway: gateway(subnet),
            subnet: subnet_cidr(subnet),
            clients_connected,
        }
    }
}
