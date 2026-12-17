//! Policy routes: traffic from these sources to these destinations goes via
//! a VPN tunnel or an uplink interface, or is blocked.
//!
//! - Types and validation: [`model`](self::model) ([`RouteRequest`],
//!   [`RouteSettings`], [`Source`], [`Destination`], [`Via`], [`Ipv4Net`]).
//! - [`RouteStore`] persists the ordered list (see [`store`](self::store)).
//! - [`render`](self::render) turns routes + a [`Snapshot`] of the live
//!   system into an nftables ruleset and an `ip -batch` file (pure).
//! - [`RoutingBackend`] is the port that loads them (systemd oneshot units
//!   on the Pi); [`RouteService`] combines everything.
//!
//! How it works on the Pi: route `N` (1–32) marks matching packets with
//! fwmark `0x5200 | N` in nftables (first match wins, list order); an
//! `ip rule` at priority `10000 + position` sends that mark to table
//! `1000 + N`, which holds the target's default route (and an `unreachable`
//! fallback when the kill switch is on). Forwarded marked flows get the
//! conntrack mark [`CT_MARK`], which the hotspot isolation exempts, and are
//! masqueraded. OpenVPN's own packets carry [`VPN_SOCKET_MARK`] and are never
//! matched. IPv4 only.
//!
//! This module has no HTTP, D-Bus or async-runtime dependency.

pub mod model;
mod render;
mod snapshot;
mod store;

use std::collections::HashMap;
use std::fmt;
use std::net::Ipv4Addr;
use std::path::Path;
use std::sync::{Arc, Mutex, MutexGuard};

pub use self::model::{
    Destination, DestinationSpec, HOTSPOT_DESTINATION, IfaceName, Ipv4Net, ReorderRequest, Route,
    RouteConfig, RouteList, RouteRequest, RouteSettings, RouteStatus, Source, SourceSpec, Via,
    ViaSpec,
};
pub use self::render::{route_mark, route_priority, route_table};
pub use self::snapshot::{
    HotspotSubnet, IfaceAddr, PROC_NET_ROUTE, PROC_NET_ROUTE_MAX_BYTES, Snapshot,
    parse_proc_net_route,
};
pub use self::store::{
    IP_FILE, NFT_FILE, ROUTES_FILE, RouteStore, SYSCTL_ORIGINAL_FILE, SysctlOriginal,
};
pub use crate::fsutil::LoadWarning;
pub use crate::hotspot::NFT_PATH;
pub use crate::vpn::VPN_SOCKET_MARK;
pub use crate::wifi::BoxFuture;

use self::render::{PlannedStatus, render};
use self::store::Rendered;
use crate::hotspot::HotspotService;
use crate::reset::{CategoryResult, Outcome, ResetCategory};
use crate::vpn::VpnService;
use crate::{Error, Result};

/// Default routes directory (`ROUTES_DIR`).
pub const ROUTES_DIR: &str = "/var/lib/rpi-netmgr/routes";
/// Max number of routes (ids are `1..=MAX_ROUTES`).
pub const MAX_ROUTES: u8 = 32;
/// Max sources / destinations per route.
pub const MAX_SOURCES: usize = 8;
pub const MAX_DESTINATIONS: usize = 8;
/// Max route name length, in characters.
pub const NAME_MAX_CHARS: usize = 64;

/// fwmark base: route `N` uses `MARK_BASE | N`.
pub const MARK_BASE: u32 = 0x5200;
/// Mask that identifies our marks (`mark & MARK_MASK == MARK_BASE`).
pub const MARK_MASK: u32 = 0xff00;
/// Mask of the `ip rule` fwmark match (`fwmark 0x52NN/0xffff`).
pub const RULE_MARK_MASK: u32 = 0xffff;
/// Conntrack mark of flows a route allowed (exempt from hotspot isolation).
pub const CT_MARK: u32 = 0x5252;
/// Route `N` uses routing table `TABLE_BASE + N` (1001–1032).
pub const TABLE_BASE: u32 = 1000;
/// The route at list position `p` (0-based) has `ip rule` priority
/// `PRIORITY_BASE + p` (10000–10031).
pub const PRIORITY_BASE: u32 = 10000;
/// Metric of the kill-switch `unreachable default` route (the largest, so
/// it only applies when no real default exists).
pub const UNREACHABLE_METRIC: u32 = u32::MAX;
/// The nftables table (family `ip`) the ruleset owns.
pub const NFT_TABLE: &str = "rpi_netmgr_routes";

/// Transient oneshot unit that loads the ip batch:
/// `[IP_PATH, "-force", "-batch", <ROUTES_DIR/routes.ip>]`.
pub const IP_UNIT: &str = "rpi-netmgr-routes-ip.service";
/// Transient oneshot unit that loads the ruleset:
/// `[NFT_PATH, "-f", <ROUTES_DIR/routes.nft>]`.
pub const FW_UNIT: &str = "rpi-netmgr-routes-fw.service";
/// Transient oneshot unit that enables forwarding:
/// `[SYSCTL_PATH, "-w", SYSCTL_SETTINGS…]`.
pub const SYSCTL_UNIT: &str = "rpi-netmgr-routes-sysctl.service";
/// The iproute2 binary.
pub const IP_PATH: &str = "/usr/sbin/ip";
/// The sysctl binary (procps).
pub const SYSCTL_PATH: &str = "/usr/sbin/sysctl";
/// Arguments of `ip` before the batch file path.
pub const IP_ARGS: [&str; 2] = ["-force", "-batch"];
/// Arguments of `nft` before the ruleset path.
pub const NFT_ARGS: [&str; 1] = ["-f"];
/// Arguments of `sysctl` (complete).
pub const SYSCTL_ARGS: [&str; 3] = [
    "-w",
    "net.ipv4.ip_forward=1",
    "net.ipv4.conf.all.rp_filter=2",
];

/// `net.ipv4.ip_forward` in procfs.
pub const PROC_IP_FORWARD: &str = "/proc/sys/net/ipv4/ip_forward";
/// `net.ipv4.conf.all.rp_filter` in procfs.
pub const PROC_RP_FILTER_ALL: &str = "/proc/sys/net/ipv4/conf/all/rp_filter";

/// Whether the contents of [`PROC_IP_FORWARD`] and [`PROC_RP_FILTER_ALL`]
/// mean "forwarding on, loose reverse-path filter": `1` and `2` (surrounding
/// whitespace ignored).
pub fn forwarding_values_ok(ip_forward: &str, rp_filter_all: &str) -> bool {
    ip_forward.trim() == "1" && rp_filter_all.trim() == "2"
}

/// Parses the contents of [`PROC_IP_FORWARD`] and [`PROC_RP_FILTER_ALL`]
/// (surrounding whitespace ignored) into `(ip_forward, rp_filter)`.
///
/// Errors: [`Error::Command`] if either isn't a small unsigned integer.
pub fn parse_forwarding_values(ip_forward: &str, rp_filter_all: &str) -> Result<(u8, u8)> {
    let parse = |name: &str, s: &str| {
        s.trim()
            .parse::<u8>()
            .map_err(|_| Error::Command(format!("unexpected value of {name}")))
    };
    Ok((
        parse("net.ipv4.ip_forward", ip_forward)?,
        parse("net.ipv4.conf.all.rp_filter", rp_filter_all)?,
    ))
}

/// The complete `sysctl` arguments of
/// [`RoutingBackend::restore_forwarding`]:
/// `["-w", "net.ipv4.ip_forward=<a>", "net.ipv4.conf.all.rp_filter=<b>"]`.
///
/// Errors: [`Error::InvalidInput`] unless `ip_forward` is 0–1 and
/// `rp_filter` is 0–2.
pub fn restore_sysctl_args(ip_forward: u8, rp_filter: u8) -> Result<[String; 3]> {
    if ip_forward > 1 || rp_filter > 2 {
        return Err(Error::InvalidInput(
            "forwarding sysctl values out of range".into(),
        ));
    }
    Ok([
        "-w".to_owned(),
        format!("net.ipv4.ip_forward={ip_forward}"),
        format!("net.ipv4.conf.all.rp_filter={rp_filter}"),
    ])
}

// ---------------------------------------------------------------------------
// Backend port
// ---------------------------------------------------------------------------

/// Loads the rendered files (transient systemd oneshot units on the Pi) and
/// reads the default gateways.
///
/// Object-safe; use as `Arc<dyn RoutingBackend>`. Every path is generated by
/// [`RouteService`] (never user input). [`RouteService`] runs at most one
/// load sequence at a time, and each load must read the file when it runs.
/// Return [`Error::Unavailable`] when systemd isn't reachable.
pub trait RoutingBackend: Send + Sync {
    /// Runs `ip -force -batch <path>` ([`IP_UNIT`], [`IP_PATH`],
    /// [`IP_ARGS`]) and waits for it. A non-zero exit status is an error.
    fn apply_ip<'a>(&'a self, path: &'a Path) -> BoxFuture<'a, Result<()>>;

    /// Runs `nft -f <path>` ([`FW_UNIT`], [`NFT_PATH`], [`NFT_ARGS`]) and
    /// waits for it. A failed load is an error.
    fn apply_nft<'a>(&'a self, path: &'a Path) -> BoxFuture<'a, Result<()>>;

    /// Runs `sysctl -w net.ipv4.ip_forward=1 net.ipv4.conf.all.rp_filter=2`
    /// ([`SYSCTL_UNIT`], [`SYSCTL_PATH`], [`SYSCTL_ARGS`]) and waits for it.
    fn enable_forwarding(&self) -> BoxFuture<'_, Result<()>>;

    /// The current `(ip_forward, all.rp_filter)`: reads
    /// [`PROC_IP_FORWARD`] and [`PROC_RP_FILTER_ALL`] (parse them with
    /// [`parse_forwarding_values`]). Used before the first `sysctl` run to
    /// record the original values, and by forced reconciles to repair an
    /// external change without re-running `sysctl` every time (anything but
    /// `(1, 2)`, or an error, counts as "not enabled").
    fn read_forwarding(&self) -> BoxFuture<'_, Result<(u8, u8)>>;

    /// Runs `sysctl -w net.ipv4.ip_forward=<ip_forward>
    /// net.ipv4.conf.all.rp_filter=<rp_filter>` ([`SYSCTL_UNIT`],
    /// [`SYSCTL_PATH`]) and waits for it; the arguments are built with
    /// [`restore_sysctl_args`]. The service only passes values in range
    /// (`ip_forward` 0–1, `rp_filter` 0–2).
    fn restore_forwarding(&self, ip_forward: u8, rp_filter: u8) -> BoxFuture<'_, Result<()>>;

    /// Whether [`IP_PATH`], [`NFT_PATH`] and [`SYSCTL_PATH`] exist. Cheap and
    /// synchronous.
    fn tools_available(&self) -> bool;

    /// Default gateway per interface: reads at most
    /// [`PROC_NET_ROUTE_MAX_BYTES`] of [`PROC_NET_ROUTE`] and parses it with
    /// [`parse_proc_net_route`]. A missing file means no gateways.
    fn default_gateways(&self) -> BoxFuture<'_, Result<HashMap<String, Ipv4Addr>>>;
}

// ---------------------------------------------------------------------------
// Service
// ---------------------------------------------------------------------------

/// Locks `m`, ignoring poisoning (every critical section leaves the data
/// consistent: the store only changes after a successful write).
fn lock<T>(m: &Mutex<T>) -> MutexGuard<'_, T> {
    m.lock().unwrap_or_else(|e| e.into_inner())
}

/// What the last successful loads applied (`None`: not loaded, or the last
/// load failed), and the last failed loads.
#[derive(Debug, Default)]
struct Applied {
    nft: Option<String>,
    ip: Option<String>,
    forwarding: bool,
    /// Text and error of the last failed nft / ip load. The same text is
    /// only retried on `force` (cleared on success). A held-back retry
    /// returns exactly this error again, so callers can deduplicate logs.
    failed_nft: Option<(String, Error)>,
    failed_ip: Option<(String, Error)>,
    /// Error of the last failed `sysctl`; only retried on `force`.
    failed_forwarding: Option<Error>,
}

/// Appended to the status detail of routes whose rules failed to load (not
/// to the returned error, which stays identical between retries).
const RETRY_NOTE: &str = "retried when the routes change or on the next full refresh";

/// Whether a file must be loaded: its text differs from what is loaded and
/// it isn't the text whose load just failed (that is only retried on
/// `force`), or `force` with ≥1 enabled route. `Err` carries the earlier
/// error of a failed text that is not retried now.
fn file_due(
    applied: Option<&str>,
    failed: Option<&(String, Error)>,
    text: &str,
    force: bool,
    any_enabled: bool,
) -> std::result::Result<bool, Error> {
    let changed = applied != Some(text);
    match failed {
        Some((t, e)) if changed && t == text && !force => Err(e.clone()),
        _ => Ok(changed || (force && any_enabled)),
    }
}

/// Route management on top of a [`RoutingBackend`], a [`RouteStore`], the
/// [`HotspotService`] and the [`VpnService`].
///
/// Concurrency: the store and the status map sit behind std mutexes that
/// are never held across an `.await`. Reconciles (load sequences) are
/// serialized by an async mutex (`futures_util::lock::Mutex`, runtime
/// agnostic), so two loads never interleave.
///
/// Blocking I/O: mutations write `routes.json`, and reconciles write
/// `routes.ip`/`routes.nft` (a few KiB) with `fsync` inline, only when the
/// content changed.
pub struct RouteService {
    backend: Arc<dyn RoutingBackend>,
    store: Mutex<RouteStore>,
    hotspot: Arc<HotspotService>,
    vpn: Arc<VpnService>,
    /// Serializes reconciles; holds what is loaded.
    applied: futures_util::lock::Mutex<Applied>,
    /// Status and detail per route id, from the last reconcile.
    status: Mutex<HashMap<u8, (RouteStatus, Option<String>)>>,
}

impl fmt::Debug for RouteService {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("RouteService")
            .field("store", &*lock(&self.store))
            .field("status", &*lock(&self.status))
            .finish_non_exhaustive()
    }
}

impl RouteService {
    /// Creates the service. Call [`Self::reconcile`] afterwards (after the
    /// hotspot and VPN reconciles) to apply the stored routes.
    pub fn new(
        backend: Arc<dyn RoutingBackend>,
        store: RouteStore,
        hotspot: Arc<HotspotService>,
        vpn: Arc<VpnService>,
    ) -> Self {
        Self {
            backend,
            store: Mutex::new(store),
            hotspot,
            vpn,
            applied: futures_util::lock::Mutex::new(Applied::default()),
            status: Mutex::default(),
        }
    }

    /// All routes in list order with their status from the last reconcile,
    /// plus whether the tools are installed (`GET /routes`).
    pub async fn list(&self) -> Result<RouteList> {
        let routes = lock(&self.store).routes();
        Ok(RouteList {
            available: self.backend.tools_available(),
            routes: routes.into_iter().map(|r| self.view(r)).collect(),
        })
    }

    /// The route with `id`.
    ///
    /// Errors: [`Error::NotFound`].
    pub async fn get(&self, id: u8) -> Result<Route> {
        let route = lock(&self.store).get(id)?.clone();
        Ok(self.view(route))
    }

    /// Validates and appends a new route (lowest free id), then reconciles.
    /// A failed reconcile doesn't fail the call: the route is saved and its
    /// status is `error`.
    ///
    /// Errors: [`Error::InvalidInput`] (see [`RouteRequest::validate`]),
    /// [`Error::Conflict`] (duplicate name, 32 routes), [`Error::Command`]
    /// (write).
    pub async fn create(&self, req: RouteRequest) -> Result<Route> {
        let settings = req.validate()?;
        let route = lock(&self.store).create(settings)?;
        self.after_change().await;
        self.get(route.id).await
    }

    /// Replaces route `id` (full replace, keeps its position), then
    /// reconciles (see [`Self::create`]).
    ///
    /// Errors: [`Error::NotFound`], [`Error::InvalidInput`],
    /// [`Error::Conflict`] (duplicate name), [`Error::Command`].
    pub async fn update(&self, id: u8, req: RouteRequest) -> Result<Route> {
        lock(&self.store).get(id)?;
        let settings = req.validate()?;
        lock(&self.store).replace(id, settings)?;
        self.after_change().await;
        self.get(id).await
    }

    /// Deletes route `id`, then reconciles.
    ///
    /// Errors: [`Error::NotFound`], [`Error::Command`].
    pub async fn delete(&self, id: u8) -> Result<()> {
        lock(&self.store).remove(id)?;
        lock(&self.status).remove(&id);
        self.after_change().await;
        Ok(())
    }

    /// Enables or disables route `id`, then reconciles.
    ///
    /// Errors: [`Error::NotFound`], [`Error::Command`].
    pub async fn set_enabled(&self, id: u8, enabled: bool) -> Result<Route> {
        lock(&self.store).set_enabled(id, enabled)?;
        self.after_change().await;
        self.get(id).await
    }

    /// Reorders the routes (`ids` must be a permutation of all ids), then
    /// reconciles. Returns all routes in the new order.
    ///
    /// Errors: [`Error::InvalidInput`], [`Error::Command`].
    pub async fn reorder(&self, ids: &[u8]) -> Result<Vec<Route>> {
        lock(&self.store).reorder(ids)?;
        self.after_change().await;
        Ok(self.list().await?.routes)
    }

    /// Renders the routes against the live state and loads what changed:
    ///
    /// 1. Snapshot: interface addresses, default gateways (backend),
    ///    hotspots, VPN configs.
    /// 2. Render `routes.nft` and `routes.ip`; write each only if its text
    ///    changed.
    /// 3. Load, in order, `sysctl` (only with ≥1 enabled route: once per
    ///    process, or on `force` when [`RoutingBackend::read_forwarding`]
    ///    doesn't read `(1, 2)`; before it runs, the original values are
    ///    recorded once, see [`SysctlOriginal`]), `nft` (if its text differs from what is
    ///    loaded, or `force` with ≥1 enabled route), then `ip` (same rule).
    ///    The first failure stops the sequence. A failed text (or a failed
    ///    `sysctl`) is not retried by a non-forced call: it returns exactly
    ///    the earlier error again (same text, so callers can deduplicate
    ///    logs) until the rendering changes or `force` is set.
    /// 4. Record the per-route status (a failed load turns every rendered
    ///    route into `error` with the load error plus a retry note as
    ///    detail).
    ///
    /// Without the tools nothing is loaded; that is an error only while a
    /// route is enabled. Calls are serialized; no std mutex is held across
    /// an `.await`. Returns the first error for the caller to log.
    pub async fn reconcile(&self, force: bool) -> Result<()> {
        let mut applied = self.applied.lock().await;

        let mut snap = Snapshot {
            hotspots: self.hotspot.subnets(),
            vpns: self.vpn.config_names(),
            ..Snapshot::default()
        };
        snap.read_addresses();
        let gateways = self.backend.default_gateways().await;
        let gateway_err = gateways.as_ref().err().map(ToString::to_string);
        snap.gateways = gateways.unwrap_or_default();

        let routes = lock(&self.store).routes();
        let out = render(&routes, &snap);

        let (result, load_failed) = self.load(&mut applied, &out, force).await;
        drop(applied);

        let mut statuses = out.statuses;
        if let Err(e) = &result {
            let detail = if load_failed {
                format!("{e} ({RETRY_NOTE})")
            } else {
                e.to_string()
            };
            for s in statuses.iter_mut().filter(|s| s.rendered) {
                s.status = RouteStatus::Error;
                s.detail = Some(detail.clone());
            }
        }
        if let Some(e) = gateway_err {
            // Interface routes without a gateway still work through
            // `default dev`; just tell the user why.
            for (s, r) in statuses.iter_mut().zip(&routes) {
                if s.status == RouteStatus::Active
                    && matches!(r.settings.via, Via::Interface { .. })
                    && s.detail.is_none()
                {
                    s.detail = Some(format!("could not read the gateways: {e}"));
                }
            }
        }
        self.record(statuses);
        result
    }

    // -- helpers ------------------------------------------------------------

    /// Runs the due loads. Returns the result and whether it failed in (or
    /// was held back after) a backend load step, as opposed to a missing
    /// tool or a file write.
    async fn load(
        &self,
        applied: &mut Applied,
        out: &render::RenderOutput,
        force: bool,
    ) -> (Result<()>, bool) {
        match self.load_inner(applied, out, force).await {
            Ok(()) => (Ok(()), false),
            Err((e, load_failed)) => (Err(e), load_failed),
        }
    }

    async fn load_inner(
        &self,
        applied: &mut Applied,
        out: &render::RenderOutput,
        force: bool,
    ) -> std::result::Result<(), (Error, bool)> {
        let not_retried = |e: Error| Err((e, true));
        let nft_due = match file_due(
            applied.nft.as_deref(),
            applied.failed_nft.as_ref(),
            &out.nft,
            force,
            out.any_enabled,
        ) {
            Ok(due) => due,
            Err(e) => return not_retried(e),
        };
        let sysctl_due = out.any_enabled
            && (!applied.forwarding
                || (force && !matches!(self.backend.read_forwarding().await, Ok((1, 2)))));
        if sysctl_due
            && !force
            && let Some(e) = &applied.failed_forwarding
        {
            return not_retried(e.clone());
        }
        // ip is checked after nft: a failed nft load stops the sequence
        // anyway.
        let ip_due = match file_due(
            applied.ip.as_deref(),
            applied.failed_ip.as_ref(),
            &out.ip,
            force,
            out.any_enabled,
        ) {
            Ok(due) => due,
            Err(e) if !nft_due && !sysctl_due => return not_retried(e),
            Err(_) => false,
        };
        if !nft_due && !ip_due && !sysctl_due {
            return Ok(());
        }
        if !self.backend.tools_available() {
            return if out.any_enabled {
                Err((
                    Error::Unavailable(format!(
                        "{IP_PATH}, {NFT_PATH} or {SYSCTL_PATH} is not installed"
                    )),
                    false,
                ))
            } else {
                Ok(())
            };
        }

        let (nft_path, ip_path) = {
            let mut store = lock(&self.store);
            let write = |store: &mut RouteStore, which, text: &str| {
                store.write_rendered(which, text).map_err(|e| (e, false))
            };
            (
                write(&mut store, Rendered::Nft, &out.nft)?,
                write(&mut store, Rendered::Ip, &out.ip)?,
            )
        };

        if sysctl_due {
            applied.forwarding = false;
            if let Err(e) = self.record_sysctl_original().await {
                applied.failed_forwarding = Some(e.clone());
                return Err((e, true));
            }
            if let Err(e) = self.backend.enable_forwarding().await {
                applied.failed_forwarding = Some(e.clone());
                return Err((e, true));
            }
            applied.forwarding = true;
            applied.failed_forwarding = None;
        }
        if nft_due {
            applied.nft = None;
            if let Err(e) = self.backend.apply_nft(&nft_path).await {
                applied.failed_nft = Some((out.nft.clone(), e.clone()));
                return Err((e, true));
            }
            applied.nft = Some(out.nft.clone());
            applied.failed_nft = None;
        }
        // An ip text whose load failed and that isn't retried now (see
        // `file_due`) still reports its error after the other loads.
        match file_due(
            applied.ip.as_deref(),
            applied.failed_ip.as_ref(),
            &out.ip,
            force,
            out.any_enabled,
        ) {
            Ok(_) if ip_due => {
                applied.ip = None;
                if let Err(e) = self.backend.apply_ip(&ip_path).await {
                    applied.failed_ip = Some((out.ip.clone(), e.clone()));
                    return Err((e, true));
                }
                applied.ip = Some(out.ip.clone());
                applied.failed_ip = None;
                Ok(())
            }
            Ok(_) => Ok(()),
            Err(e) => not_retried(e),
        }
    }

    /// Records the current forwarding sysctls in `sysctl-original.json`
    /// before the first `sysctl` run, unless a record already exists (it is
    /// never overwritten). Values that already are `(1, 2)`, or can't be
    /// read or are out of range, are recorded as unknown (it can't be told
    /// whether something else set them). Called with the reconcile lock
    /// held, so two records never race.
    ///
    /// Errors: [`Error::Command`] if the record can't be written; the
    /// caller then doesn't change the sysctls.
    async fn record_sysctl_original(&self) -> Result<()> {
        if lock(&self.store).has_sysctl_original() {
            return Ok(());
        }
        let original = match self.backend.read_forwarding().await {
            Ok((1, 2)) | Err(_) => SysctlOriginal::Unknown,
            Ok((a, b)) => SysctlOriginal::known(a, b).unwrap_or(SysctlOriginal::Unknown),
        };
        lock(&self.store).record_sysctl_original(original)?;
        Ok(())
    }

    /// Reset step "routes": deletes every route, then always writes and
    /// loads the empty state (nft: the table is removed; ip: every rule
    /// priority and table the routes own is flushed), even when nothing is
    /// stored or nothing was loaded by this process. The forwarding
    /// sysctls are left alone (see [`Self::reset_forwarding`]).
    ///
    /// Best effort: a failed store write doesn't stop the unload. Without
    /// the tools nothing can have been loaded, so nothing is unloaded.
    /// Holds the reconcile lock throughout; no std mutex across an
    /// `.await`.
    pub async fn reset_all(&self) -> CategoryResult {
        let mut out = Outcome::default();
        let mut applied = self.applied.lock().await;

        match lock(&self.store).clear() {
            Ok(n) => {
                out.removed = u32::try_from(n).unwrap_or(u32::MAX);
                out.progressed = true;
            }
            Err(e) => out.problem(format!("could not delete the routes: {e}")),
        }
        lock(&self.status).clear();

        let empty = render(&[], &Snapshot::default());
        if !self.backend.tools_available() {
            out.note(format!(
                "{IP_PATH}, {NFT_PATH} or {SYSCTL_PATH} is not installed; nothing to unload"
            ));
        } else {
            let paths = {
                let mut store = lock(&self.store);
                store
                    .write_rendered(Rendered::Nft, &empty.nft)
                    .and_then(|nft| {
                        store
                            .write_rendered(Rendered::Ip, &empty.ip)
                            .map(|ip| (nft, ip))
                    })
            };
            match paths {
                Err(e) => out.problem(format!("could not write the empty rules: {e}")),
                Ok((nft_path, ip_path)) => {
                    applied.nft = None;
                    match self.backend.apply_nft(&nft_path).await {
                        Ok(()) => {
                            applied.nft = Some(empty.nft.clone());
                            applied.failed_nft = None;
                            out.progressed = true;
                        }
                        Err(e) => {
                            applied.failed_nft = Some((empty.nft.clone(), e.clone()));
                            out.problem(format!("could not remove the firewall table: {e}"));
                        }
                    }
                    applied.ip = None;
                    match self.backend.apply_ip(&ip_path).await {
                        Ok(()) => {
                            applied.ip = Some(empty.ip.clone());
                            applied.failed_ip = None;
                            out.progressed = true;
                        }
                        Err(e) => {
                            applied.failed_ip = Some((empty.ip.clone(), e.clone()));
                            out.problem(format!("could not remove the routing rules: {e}"));
                        }
                    }
                }
            }
        }
        drop(applied);
        out.into_result(ResetCategory::Routes)
    }

    /// Reset step "forwarding": restores the recorded original sysctls
    /// (`sysctl-original.json`), then deletes the record. A missing or
    /// unknown record is `skipped` with the detail "original values
    /// unknown; left as is" (an unknown record is deleted too). Only
    /// in-range values are ever passed to the backend. Afterwards the next
    /// enabled route runs `sysctl` (and records the original) again.
    ///
    /// Call it only after [`Self::reset_all`] succeeded (enabled routes need
    /// forwarding). Holds the reconcile lock throughout.
    pub async fn reset_forwarding(&self) -> CategoryResult {
        const UNKNOWN: &str = "original values unknown; left as is";
        let category = ResetCategory::Forwarding;
        let mut out = Outcome::default();
        let mut applied = self.applied.lock().await;

        let record = lock(&self.store).read_sysctl_original();
        let (ip_forward, rp_filter) = match record {
            Err(e) => {
                out.problem(format!("could not read the original values: {e}"));
                return out.into_result(category);
            }
            Ok(None) => return CategoryResult::skipped(category, UNKNOWN),
            Ok(Some(SysctlOriginal::Unknown)) => {
                let removed = lock(&self.store).remove_sysctl_original();
                return match removed {
                    Ok(()) => CategoryResult::skipped(category, UNKNOWN),
                    Err(e) => CategoryResult::skipped(category, format!("{UNKNOWN}; {e}")),
                };
            }
            Ok(Some(SysctlOriginal::Known {
                ip_forward,
                rp_filter,
            })) => (ip_forward, rp_filter),
        };
        if let Err(e) = restore_sysctl_args(ip_forward, rp_filter) {
            out.problem(e.to_string());
            return out.into_result(category);
        }
        if let Err(e) = self.backend.restore_forwarding(ip_forward, rp_filter).await {
            out.problem(format!("could not restore the original values: {e}"));
            return out.into_result(category);
        }
        applied.forwarding = false;
        applied.failed_forwarding = None;
        out.removed_one();
        out.note(format!(
            "restored net.ipv4.ip_forward={ip_forward}, net.ipv4.conf.all.rp_filter={rp_filter}"
        ));
        if let Err(e) = lock(&self.store).remove_sysctl_original() {
            out.problem(e.to_string());
        }
        drop(applied);
        out.into_result(category)
    }

    /// Reconcile after an API change; its error is already recorded in the
    /// statuses.
    async fn after_change(&self) {
        let _ = self.reconcile(false).await;
    }

    fn record(&self, statuses: Vec<PlannedStatus>) {
        let mut map = lock(&self.status);
        map.clear();
        for s in statuses {
            map.insert(s.id, (s.status, s.detail));
        }
    }

    /// The route with its last known status. A route not yet reconciled is
    /// `waiting` (or `disabled`).
    fn view(&self, route: RouteConfig) -> Route {
        let (status, detail) = lock(&self.status).get(&route.id).cloned().unwrap_or((
            if route.settings.enabled {
                RouteStatus::Waiting
            } else {
                RouteStatus::Disabled
            },
            None,
        ));
        // A route toggled since the last reconcile.
        let (status, detail) = match (route.settings.enabled, status) {
            (false, _) => (RouteStatus::Disabled, None),
            (true, RouteStatus::Disabled) => (RouteStatus::Waiting, None),
            _ => (status, detail),
        };
        Route::from_config(route, status, detail)
    }
}
