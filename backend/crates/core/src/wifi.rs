//! Wi-Fi domain: types, input validation, the [`WifiBackend`] port and the
//! [`WifiService`] that switches networks per interface with revert-on-failure.
//!
//! This module has no HTTP, D-Bus or async-runtime dependency. Backends return
//! boxed `Send` futures ([`BoxFuture`]), and [`WifiService::start_connect`]
//! returns a [`ConnectTask`] that the caller spawns on its runtime.

use std::collections::{HashMap, HashSet};
use std::fmt;
use std::future::Future;
use std::net::Ipv4Addr;
use std::pin::Pin;
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::Duration;

use serde::Serialize;

use crate::discovery::is_rfc1918;
use crate::free::FreeStore;
use crate::reset::{CategoryResult, Outcome, ResetCategory};
use crate::{Error, Result};

/// How long a backend may take to activate a new connection.
pub const CONNECT_TIMEOUT: Duration = Duration::from_secs(30);
/// Max interface name length (Linux `IFNAMSIZ - 1`).
pub const IFACE_MAX_LEN: usize = 15;
/// Max SSID length in bytes (802.11).
pub const SSID_MAX_BYTES: usize = 32;
/// WPA passphrase length bounds (printable ASCII).
pub const PASSPHRASE_MIN_LEN: usize = 8;
pub const PASSPHRASE_MAX_LEN: usize = 63;
/// Length of a raw hex PSK.
pub const PSK_HEX_LEN: usize = 64;

/// A boxed, `Send` future, used to keep [`WifiBackend`] object-safe.
pub type BoxFuture<'a, T> = Pin<Box<dyn Future<Output = T> + Send + 'a>>;

/// The background work of a connect operation. Spawn it on the runtime; it
/// records the result in the [`WifiService`] when done.
pub type ConnectTask = BoxFuture<'static, ()>;

// ---------------------------------------------------------------------------
// Types
// ---------------------------------------------------------------------------

/// Kind of network interface. JSON: `"wifi"` | `"ethernet"`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum InterfaceKind {
    Wifi,
    Ethernet,
}

/// Link state of an interface.
/// JSON: `"connected"` | `"connecting"` | `"disconnected"` | `"unavailable"`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum InterfaceState {
    Connected,
    Connecting,
    Disconnected,
    /// The device exists but can't be used (e.g. radio off, unmanaged).
    Unavailable,
}

/// A network interface as reported by the backend.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Interface {
    /// Kernel interface name, e.g. `wlan0`.
    pub name: String,
    pub kind: InterfaceKind,
    pub state: InterfaceState,
    /// SSID of the active network (Wi-Fi only).
    pub ssid: Option<String>,
    /// Signal strength 0–100 of the active access point (Wi-Fi only).
    pub signal: Option<u8>,
    /// First IPv4 address, serialized as a dotted string.
    pub ipv4: Option<Ipv4Addr>,
}

/// An interface together with its latest connect operation, as returned by
/// [`WifiService::interfaces`]. Serializes flat:
/// `{"name","kind","state","ssid","signal","ipv4","operation":null|{…},"free":bool}`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct InterfaceStatus {
    #[serde(flatten)]
    pub interface: Interface,
    pub operation: Option<Operation>,
    /// Whether the interface is freed (kept disconnected, autoconnect off);
    /// see [`WifiService::free`].
    pub free: bool,
}

/// A Wi-Fi network from a scan. JSON: `{"ssid","signal","secure","in_use"}`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct WifiNetwork {
    pub ssid: String,
    /// Signal strength 0–100.
    pub signal: u8,
    /// Whether the network needs a password.
    pub secure: bool,
    /// Whether the interface is currently connected to it.
    pub in_use: bool,
}

/// State of a connect operation.
/// JSON: `"connecting"` | `"succeeded"` | `"failed"`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum OperationState {
    Connecting,
    Succeeded,
    Failed,
}

/// Why a connect failed.
/// JSON: `"wrong_password"` | `"not_found"` | `"timeout"` | `"failed"`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, thiserror::Error)]
#[serde(rename_all = "snake_case")]
pub enum ConnectErrorCode {
    #[error("wrong password")]
    WrongPassword,
    #[error("network not found")]
    NotFound,
    #[error("timed out")]
    Timeout,
    #[error("connection failed")]
    Failed,
}

/// The latest connect operation on an interface.
/// JSON: `{"state","ssid","error":null|code,"reverted"}`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Operation {
    pub state: OperationState,
    /// The SSID the operation tries to connect to.
    pub ssid: String,
    /// Set when `state == Failed`.
    pub error: Option<ConnectErrorCode>,
    /// Whether the previous connection was re-activated after a failure.
    pub reverted: bool,
}

impl Operation {
    fn connecting(ssid: &str) -> Self {
        Self {
            state: OperationState::Connecting,
            ssid: ssid.to_owned(),
            error: None,
            reverted: false,
        }
    }
}

/// Opaque reference to a backend connection profile (for NetworkManager, the
/// D-Bus object path of the settings connection).
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct ConnRef(String);

impl ConnRef {
    pub fn new(id: impl Into<String>) -> Self {
        Self(id.into())
    }

    pub fn as_str(&self) -> &str {
        &self.0
    }
}

/// NetworkManager `user.data` key that marks Wi-Fi client profiles the app
/// created (value [`APP_PROFILE_TAG_VALUE`]). [`WifiBackend::connect`] sets
/// it on new profiles.
pub const APP_PROFILE_TAG_KEY: &str = "rpi-netmgr.created";
/// Value of [`APP_PROFILE_TAG_KEY`].
pub const APP_PROFILE_TAG_VALUE: &str = "1";

/// `connection.id` the app has always given the client profiles it creates:
/// `"<ssid> (<iface>)"`. A wireless profile with exactly this id (for its
/// own SSID and bound interface) counts as created by the app.
pub fn app_profile_id(ssid: &str, iface: &str) -> String {
    format!("{ssid} ({iface})")
}

/// A Wi-Fi client profile the app created, as listed by
/// [`WifiBackend::app_profiles`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AppProfile {
    pub conn: ConnRef,
    /// The interface the profile is bound to, if any.
    pub iface: Option<String>,
    pub ssid: String,
    /// Whether it is active or activating right now.
    pub active: bool,
}

/// Successful [`WifiBackend::connect`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Connected {
    /// The profile that is now active.
    pub conn: ConnRef,
    /// Whether the backend created this profile (vs. reusing an existing one).
    pub created: bool,
}

/// Failed [`WifiBackend::connect`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ConnectFailure {
    pub code: ConnectErrorCode,
    /// A profile the backend created during this attempt, if any. The service
    /// deletes it before reverting. Reused profiles must not be reported here.
    pub created: Option<ConnRef>,
}

impl ConnectFailure {
    /// A failure that left no new profile behind.
    pub fn new(code: ConnectErrorCode) -> Self {
        Self {
            code,
            created: None,
        }
    }
}

// ---------------------------------------------------------------------------
// Validation
// ---------------------------------------------------------------------------

/// A validated Wi-Fi password: 8–63 printable ASCII characters (passphrase)
/// or exactly 64 hex characters (raw PSK).
///
/// `Debug` is redacted, and the type deliberately implements neither
/// `Serialize` nor `Display`.
#[derive(Clone, PartialEq, Eq)]
pub struct Password(String);

impl fmt::Debug for Password {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("Password(<redacted>)")
    }
}

impl Password {
    /// Validates `value`. The error message never contains the password.
    pub fn new(value: String) -> Result<Self> {
        validate_password(&value)?;
        Ok(Self(value))
    }

    /// The password itself, for handing to the network stack. Never log it.
    pub fn expose(&self) -> &str {
        &self.0
    }

    /// Whether this is a 64-hex raw PSK rather than a passphrase.
    pub fn is_raw_psk(&self) -> bool {
        self.0.len() == PSK_HEX_LEN
    }
}

/// A validated connect request: SSID plus optional password (`None` for open
/// networks). `Debug` doesn't show the password.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ConnectRequest {
    ssid: String,
    password: Option<Password>,
}

impl ConnectRequest {
    /// Validates both fields; returns [`Error::InvalidInput`] on failure.
    pub fn new(ssid: String, password: Option<String>) -> Result<Self> {
        validate_ssid(&ssid)?;
        let password = password.map(Password::new).transpose()?;
        Ok(Self { ssid, password })
    }

    pub fn ssid(&self) -> &str {
        &self.ssid
    }

    pub fn password(&self) -> Option<&Password> {
        self.password.as_ref()
    }
}

/// Interface name: `^[a-zA-Z0-9_-]{1,15}$`.
pub fn validate_iface_name(name: &str) -> Result<()> {
    let ok = (1..=IFACE_MAX_LEN).contains(&name.len())
        && name
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-');
    if ok {
        Ok(())
    } else {
        Err(Error::InvalidInput("invalid interface name".into()))
    }
}

/// SSID: 1–32 bytes of UTF-8 with no control characters.
pub fn validate_ssid(ssid: &str) -> Result<()> {
    if ssid.is_empty() || ssid.len() > SSID_MAX_BYTES {
        return Err(Error::InvalidInput(format!(
            "SSID must be 1-{SSID_MAX_BYTES} bytes"
        )));
    }
    if ssid.chars().any(char::is_control) {
        return Err(Error::InvalidInput(
            "SSID must not contain control characters".into(),
        ));
    }
    Ok(())
}

/// Password: 8–63 printable ASCII characters, or exactly 64 hex characters.
pub fn validate_password(password: &str) -> Result<()> {
    let len = password.len();
    let printable = password.bytes().all(|b| (0x20..=0x7e).contains(&b));
    let passphrase = (PASSPHRASE_MIN_LEN..=PASSPHRASE_MAX_LEN).contains(&len) && printable;
    let raw_psk = len == PSK_HEX_LEN && password.bytes().all(|b| b.is_ascii_hexdigit());
    if passphrase || raw_psk {
        Ok(())
    } else {
        Err(Error::InvalidInput(format!(
            "password must be {PASSPHRASE_MIN_LEN}-{PASSPHRASE_MAX_LEN} printable ASCII \
             characters or {PSK_HEX_LEN} hex characters"
        )))
    }
}

// ---------------------------------------------------------------------------
// Backend port
// ---------------------------------------------------------------------------

/// The network stack (NetworkManager on the Pi, fakes in tests).
///
/// All methods return boxed `Send` futures so the trait is object-safe and
/// usable as `Arc<dyn WifiBackend>`. Return [`Error::Unavailable`] when the
/// network stack isn't reachable. Inputs are already validated by
/// [`WifiService`].
pub trait WifiBackend: Send + Sync {
    /// All Wi-Fi and Ethernet interfaces.
    fn interfaces(&self) -> BoxFuture<'_, Result<Vec<Interface>>>;

    /// Requests a rescan on `iface`, then lists the visible networks. The raw
    /// list may contain duplicates and hidden networks; the service
    /// normalizes it.
    fn scan<'a>(&'a self, iface: &'a str) -> BoxFuture<'a, Result<Vec<WifiNetwork>>>;

    /// The profile currently active on `iface`, if any.
    fn active_connection<'a>(&'a self, iface: &'a str) -> BoxFuture<'a, Result<Option<ConnRef>>>;

    /// Connects `iface` to `req.ssid()`, reusing an existing profile for that
    /// SSID or creating an interface-bound one, and waits until it's
    /// activated or `timeout` elapses (→ [`ConnectErrorCode::Timeout`]).
    fn connect<'a>(
        &'a self,
        iface: &'a str,
        req: &'a ConnectRequest,
        timeout: Duration,
    ) -> BoxFuture<'a, std::result::Result<Connected, ConnectFailure>>;

    /// Activates an existing profile on `iface` (used to revert).
    fn activate<'a>(&'a self, iface: &'a str, conn: &'a ConnRef) -> BoxFuture<'a, Result<()>>;

    /// Deletes a profile (used to clean up a profile created by a failed
    /// connect).
    fn delete<'a>(&'a self, conn: &'a ConnRef) -> BoxFuture<'a, Result<()>>;

    /// Allows (`true`) or blocks (`false`) automatic activation of
    /// connections on `iface` (NetworkManager: the device's `Autoconnect`
    /// property). Saved profiles are left untouched. Idempotent.
    fn set_autoconnect<'a>(&'a self, iface: &'a str, enabled: bool) -> BoxFuture<'a, Result<()>>;

    /// Disconnects `iface` (deactivates its active connection). Succeeds if
    /// it is already disconnected. Idempotent.
    fn disconnect<'a>(&'a self, iface: &'a str) -> BoxFuture<'a, Result<()>>;

    /// The saved wireless client profiles the app created: those tagged
    /// with `user.data` [`APP_PROFILE_TAG_KEY`]`=`[`APP_PROFILE_TAG_VALUE`],
    /// and those whose `connection.id` is exactly
    /// [`app_profile_id`]`(ssid, iface)` for their own SSID and bound
    /// interface. Never AP (hotspot) profiles, wired profiles or other
    /// profiles. Used by [`WifiService::delete_app_profiles`].
    fn app_profiles(&self) -> BoxFuture<'_, Result<Vec<AppProfile>>>;
}

// ---------------------------------------------------------------------------
// Service
// ---------------------------------------------------------------------------

/// Message of the [`Error::Conflict`] returned by [`WifiService::free`] when
/// the safety rule fails. Clients match on this exact phrase.
pub const NO_OTHER_CONNECTED: &str = "no other connected interface";

/// Message of the [`Error::Conflict`] returned by [`WifiService::free`],
/// [`WifiService::unfree`] and [`WifiService::start_connect`] while a hotspot
/// is enabled on the interface (see [`crate::hotspot`]).
pub const HOTSPOT_ON: &str = "hotspot is on";

/// Per-interface bookkeeping. One mutex guards all sets, so "is a connect
/// running?", "is a free/unfree/reconcile/hotspot step running?" and "is a
/// hotspot enabled?" are decided atomically.
#[derive(Debug, Default)]
struct OpTable {
    /// Latest connect operation per interface.
    latest: HashMap<String, Operation>,
    /// Interfaces with a free/unfree/reconcile/hotspot step in flight.
    exclusive: HashSet<String>,
    /// Interfaces with an enabled hotspot (maintained by
    /// [`crate::hotspot::HotspotService`]).
    hotspot: HashSet<String>,
}

impl OpTable {
    fn is_connecting(&self, iface: &str) -> bool {
        self.latest
            .get(iface)
            .is_some_and(|op| op.state == OperationState::Connecting)
    }
}

type OperationMap = Arc<Mutex<OpTable>>;

/// Locks `m`, ignoring poisoning (the guarded data stays consistent because
/// every critical section is a few plain map/set updates).
fn lock<T>(m: &Mutex<T>) -> MutexGuard<'_, T> {
    m.lock().unwrap_or_else(|e| e.into_inner())
}

/// Result of [`WifiService::start_connect`].
pub struct StartedConnect {
    /// Snapshot of the new operation (state `Connecting`).
    pub operation: Operation,
    /// The switch itself. Spawn it; dropping it unfinished marks the
    /// operation `Failed`.
    pub task: ConnectTask,
}

impl fmt::Debug for StartedConnect {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("StartedConnect")
            .field("operation", &self.operation)
            .finish_non_exhaustive()
    }
}

/// Wi-Fi management on top of a [`WifiBackend`], with one connect operation
/// tracked per interface, plus freeing interfaces (see [`WifiService::free`]).
///
/// Concurrency: per interface, a connect, a free/unfree and a reconcile step
/// exclude each other. A request that hits an interface held by another one
/// fails with [`Error::Busy`] instead of waiting.
pub struct WifiService {
    backend: Arc<dyn WifiBackend>,
    operations: OperationMap,
    connect_timeout: Duration,
    /// Persisted set of freed interfaces; `None` disables freeing.
    free: Option<Mutex<FreeStore>>,
}

impl fmt::Debug for WifiService {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("WifiService")
            .field("operations", &*lock(&self.operations))
            .field("connect_timeout", &self.connect_timeout)
            .field("free", &self.free_names())
            .finish_non_exhaustive()
    }
}

impl WifiService {
    /// Creates a service with the default [`CONNECT_TIMEOUT`] and no
    /// [`FreeStore`] (so [`Self::free`] returns [`Error::Unavailable`] and no
    /// interface reports `free: true`). Add one with [`Self::with_free_store`].
    pub fn new(backend: Arc<dyn WifiBackend>) -> Self {
        Self {
            backend,
            operations: Arc::default(),
            connect_timeout: CONNECT_TIMEOUT,
            free: None,
        }
    }

    /// Attaches the persisted set of freed interfaces (see
    /// [`FreeStore::load`]). Call [`Self::reconcile_free`] afterwards to
    /// apply it to the network stack.
    pub fn with_free_store(mut self, store: FreeStore) -> Self {
        self.free = Some(Mutex::new(store));
        self
    }

    /// All interfaces, each with its latest operation (if any) and whether
    /// it is free.
    pub async fn interfaces(&self) -> Result<Vec<InterfaceStatus>> {
        let interfaces = self.backend.interfaces().await?;
        Ok(interfaces
            .into_iter()
            .map(|interface| self.status(interface))
            .collect())
    }

    /// The latest operation on `iface`, if any.
    pub fn operation(&self, iface: &str) -> Option<Operation> {
        lock(&self.operations).latest.get(iface).cloned()
    }

    /// Whether `iface` is currently in the free set.
    pub fn is_free(&self, iface: &str) -> bool {
        self.free
            .as_ref()
            .is_some_and(|store| lock(store).contains(iface))
    }

    /// Names of all freed interfaces (present or not), sorted.
    pub fn free_names(&self) -> Vec<String> {
        self.free
            .as_ref()
            .map(|store| lock(store).names())
            .unwrap_or_default()
    }

    /// Scans on `iface` and returns the normalized list (see
    /// [`normalize_scan`]).
    ///
    /// Errors: [`Error::InvalidInput`] for a malformed name,
    /// [`Error::NotFound`] if `iface` isn't a Wi-Fi interface.
    pub async fn scan(&self, iface: &str) -> Result<Vec<WifiNetwork>> {
        self.ensure_wifi_iface(iface).await?;
        let raw = self.backend.scan(iface).await?;
        Ok(normalize_scan(raw))
    }

    /// Starts switching `iface` to the network in `req`.
    ///
    /// Records a `Connecting` operation. If `iface` is free, it is unfreed
    /// first (autoconnect turned back on, then removed from the store); if
    /// that fails, it stays free, the previous operation is restored and the
    /// error is returned.
    /// Then returns the operation's snapshot plus the task that performs the
    /// switch. The task remembers the active connection, connects (with the
    /// service's timeout) and, on failure, deletes a profile it created and
    /// re-activates the previous connection. It then records `Succeeded` or
    /// `Failed { error, reverted }`.
    ///
    /// Errors: [`Error::InvalidInput`] for a malformed name,
    /// [`Error::NotFound`] if `iface` isn't a Wi-Fi interface,
    /// [`Error::Busy`] if `iface` already has a `Connecting` operation or a
    /// free/unfree/reconcile/hotspot step in flight,
    /// `Error::Conflict(`[`HOTSPOT_ON`]`)` if a hotspot is enabled on it.
    /// Unfreeing can add [`Error::Command`] (store write failed) and backend
    /// errors.
    pub async fn start_connect(&self, iface: &str, req: ConnectRequest) -> Result<StartedConnect> {
        self.ensure_wifi_iface(iface).await?;

        let operation = Operation::connecting(req.ssid());
        let previous = {
            let mut ops = lock(&self.operations);
            if ops.is_connecting(iface) {
                return Err(Error::Busy(format!(
                    "a connect operation is already running on {iface}"
                )));
            }
            if ops.exclusive.contains(iface) {
                return Err(Error::Busy(format!(
                    "another operation is already running on {iface}"
                )));
            }
            if ops.hotspot.contains(iface) {
                return Err(Error::Conflict(HOTSPOT_ON.into()));
            }
            ops.latest.insert(iface.to_owned(), operation.clone())
        };
        // Until the task exists, an error or a dropped future restores the
        // previous operation so the interface isn't left looking busy.
        let mut restore = RestoreGuard {
            operations: Arc::clone(&self.operations),
            iface: iface.to_owned(),
            previous,
            armed: true,
        };
        // The `Connecting` operation already excludes free and the
        // reconciler on this interface.
        if self.is_free(iface) {
            self.unfree_step(iface).await?;
        }
        restore.armed = false;

        let guard = OperationGuard {
            operations: Arc::clone(&self.operations),
            iface: iface.to_owned(),
            done: false,
        };
        let backend = Arc::clone(&self.backend);
        let timeout = self.connect_timeout;
        let iface = iface.to_owned();
        let task = Box::pin(async move {
            let mut guard = guard;
            let result = run_switch(backend.as_ref(), &iface, &req, timeout).await;
            guard.finish(result);
        });
        Ok(StartedConnect { operation, task })
    }

    /// Frees the Wi-Fi interface `iface`: persists it as free, turns its
    /// autoconnect off and disconnects it, then returns its fresh status
    /// (`free: true`). Saved profiles are kept. Idempotent while the safety
    /// rule holds.
    ///
    /// Checks, in this order:
    /// 1. name is valid, else [`Error::InvalidInput`];
    /// 2. `iface` is a Wi-Fi interface, else [`Error::NotFound`];
    /// 3. no connect (or other free/unfree/reconcile/hotspot step) is
    ///    running on it, else [`Error::Busy`];
    /// 4. no hotspot is enabled on it, else
    ///    `Error::Conflict(`[`HOTSPOT_ON`]`)`;
    /// 5. safety rule: another, non-free Wi-Fi/Ethernet interface is
    ///    `connected` with an RFC1918 IPv4, else
    ///    `Error::Conflict(`[`NO_OTHER_CONNECTED`]`)`.
    ///
    /// Further errors: [`Error::Unavailable`] if no [`FreeStore`] is
    /// attached, [`Error::Command`] if the store can't be written, and
    /// backend errors from `set_autoconnect`/`disconnect` (the interface then
    /// stays in the store and [`Self::reconcile_free`] retries).
    pub async fn free(&self, iface: &str) -> Result<InterfaceStatus> {
        let interfaces = self.ensure_wifi_iface(iface).await?;
        let _held = self.hold(iface, true)?;
        self.ensure_no_hotspot(iface)?;

        self.insert_if_safe(iface, &interfaces)?;
        self.backend.set_autoconnect(iface, false).await?;
        self.backend.disconnect(iface).await?;
        self.fresh_status(iface, interfaces).await
    }

    /// Makes the Wi-Fi interface `iface` usable again: turns its autoconnect
    /// back on, then removes it from the free set (so a failure leaves it
    /// free). NetworkManager then reconnects to the best saved profile by
    /// itself. Returns its fresh
    /// status (`free: false`). Idempotent; works without a [`FreeStore`].
    ///
    /// Errors: [`Error::InvalidInput`], [`Error::NotFound`] (not Wi-Fi),
    /// [`Error::Busy`] if a free/unfree/reconcile/hotspot step is running on
    /// it, `Error::Conflict(`[`HOTSPOT_ON`]`)` if a hotspot is enabled on it,
    /// [`Error::Command`] if the store can't be written, backend errors.
    pub async fn unfree(&self, iface: &str) -> Result<InterfaceStatus> {
        let interfaces = self.ensure_wifi_iface(iface).await?;
        // A running connect has already unfreed the interface, so only
        // other free/unfree/reconcile steps conflict.
        let _held = self.hold(iface, false)?;
        self.ensure_no_hotspot(iface)?;
        self.unfree_step(iface).await?;
        self.fresh_status(iface, interfaces).await
    }

    /// Turns autoconnect back on, then removes `iface` from the store. The
    /// store entry is only removed once autoconnect is on, so a failed D-Bus
    /// call leaves the interface free (and reconciled). If the store write
    /// fails, autoconnect is turned off again (best effort; the reconciler
    /// also does it because the entry is still stored). The caller must
    /// exclude the reconciler on `iface` (via [`Self::hold`] or a
    /// `Connecting` operation).
    async fn unfree_step(&self, iface: &str) -> Result<()> {
        self.backend.set_autoconnect(iface, true).await?;
        if let Err(e) = self.store_remove(iface) {
            if self.is_free(iface) {
                let _ = self.backend.set_autoconnect(iface, false).await;
            }
            return Err(e);
        }
        Ok(())
    }

    /// Re-applies the free set: for every stored interface that is present
    /// as Wi-Fi, turns autoconnect off and disconnects it if it is
    /// `connected`/`connecting`. Absent interfaces stay in the store.
    /// Interfaces that are busy (connect, free/unfree or a hotspot step
    /// running) or have a hotspot enabled are skipped. Safe to run
    /// repeatedly and concurrently with requests.
    ///
    /// Every interface is attempted; the first error is returned. Without a
    /// [`FreeStore`] (or with an empty one) this does nothing and returns
    /// `Ok(())` without calling the backend.
    pub async fn reconcile_free(&self) -> Result<()> {
        let names = self.free_names();
        if names.is_empty() {
            return Ok(());
        }
        let interfaces = self.backend.interfaces().await?;
        let mut first_err = None;
        for iface in interfaces
            .iter()
            .filter(|i| i.kind == InterfaceKind::Wifi && names.contains(&i.name))
        {
            let Ok(_held) = self.hold(&iface.name, true) else {
                continue;
            };
            // It may have been unfreed since `names` was read. An enabled
            // hotspot owns the interface: neither disconnect it nor touch
            // its autoconnect.
            if !self.is_free(&iface.name) || self.is_hotspot_on(&iface.name) {
                continue;
            }
            let result = async {
                self.backend.set_autoconnect(&iface.name, false).await?;
                if matches!(
                    iface.state,
                    InterfaceState::Connected | InterfaceState::Connecting
                ) {
                    self.backend.disconnect(&iface.name).await?;
                }
                Ok(())
            }
            .await;
            if let Err(e) = result {
                first_err.get_or_insert(e);
            }
        }
        first_err.map_or(Ok(()), Err)
    }

    /// Reset step "free": unfrees every stored interface (autoconnect back
    /// on, then removed from the store). An interface that isn't present
    /// as Wi-Fi is only removed from the store (the autoconnect flag is
    /// runtime-only). An interface with a hotspot still on, or held by
    /// another step, stays free and is reported (fail-safe), as is a failed
    /// backend call or store write. `removed` counts unfreed interfaces.
    /// No std mutex is held across an `.await`.
    pub async fn reset_free(&self) -> CategoryResult {
        let mut out = Outcome::default();
        let names = self.free_names();
        if names.is_empty() {
            return out.into_result(ResetCategory::Free);
        }
        // `None`: unknown, so try the backend for every interface.
        let present: Option<HashSet<String>> = match self.backend.interfaces().await {
            Ok(list) => Some(
                list.into_iter()
                    .filter(|i| i.kind == InterfaceKind::Wifi)
                    .map(|i| i.name)
                    .collect(),
            ),
            Err(e) => {
                out.note(format!("could not list the interfaces: {e}"));
                None
            }
        };
        for iface in names {
            let Ok(_held) = self.hold(&iface, false) else {
                out.problem(format!("{iface}: another operation is running; left free"));
                continue;
            };
            if self.is_hotspot_on(&iface) {
                out.problem(format!("{iface}: {HOTSPOT_ON}; left free"));
                continue;
            }
            let result = if present.as_ref().is_some_and(|p| !p.contains(&iface)) {
                self.store_remove(&iface)
            } else {
                self.unfree_step(&iface).await
            };
            match result {
                Ok(()) => out.removed_one(),
                Err(e) => out.problem(format!("{iface}: {e}")),
            }
        }
        out.into_result(ResetCategory::Free)
    }

    /// Reset step "wifi": deletes the Wi-Fi client profiles the app created
    /// ([`WifiBackend::app_profiles`]). With `keep_active`, profiles that
    /// are active right now are kept (the app may be connected through
    /// them) and reported as `kept: in use: <ssid>`; the result is then
    /// `partial`. `removed` counts deleted profiles.
    pub async fn delete_app_profiles(&self, keep_active: bool) -> CategoryResult {
        let mut out = Outcome::default();
        let profiles = match self.backend.app_profiles().await {
            Ok(p) => p,
            Err(e) => {
                out.problem(format!("could not list the Wi-Fi profiles: {e}"));
                return out.into_result(ResetCategory::Wifi);
            }
        };
        for profile in profiles {
            if keep_active && profile.active {
                out.progressed = true;
                out.problem(format!("kept: in use: {}", profile.ssid));
                continue;
            }
            match self.backend.delete(&profile.conn).await {
                Ok(()) => out.removed_one(),
                Err(e) => out.problem(format!(
                    "could not delete the profile for {}: {e}",
                    profile.ssid
                )),
            }
        }
        out.into_result(ResetCategory::Wifi)
    }

    /// Whether a hotspot is enabled on `iface` (see
    /// [`crate::hotspot::HotspotService`]). While it is, [`Self::free`],
    /// [`Self::unfree`] and [`Self::start_connect`] fail with
    /// `Error::Conflict(`[`HOTSPOT_ON`]`)` and [`Self::reconcile_free`]
    /// leaves the interface alone.
    pub fn is_hotspot_on(&self, iface: &str) -> bool {
        lock(&self.operations).hotspot.contains(iface)
    }

    /// Names of the interfaces with a hotspot enabled, sorted. IP discovery
    /// skips them (their address is the hotspot gateway).
    pub fn hotspot_ifaces(&self) -> Vec<String> {
        let mut names: Vec<String> = lock(&self.operations).hotspot.iter().cloned().collect();
        names.sort_unstable();
        names
    }

    /// Marks (`on`) or unmarks the hotspot on `iface`. Called by the hotspot
    /// service while it holds `iface` (see [`Self::hold`]).
    pub(crate) fn set_hotspot_on(&self, iface: &str, on: bool) {
        let mut ops = lock(&self.operations);
        if on {
            ops.hotspot.insert(iface.to_owned());
        } else {
            ops.hotspot.remove(iface);
        }
    }

    /// `Error::Conflict(`[`HOTSPOT_ON`]`)` if a hotspot is enabled on `iface`.
    fn ensure_no_hotspot(&self, iface: &str) -> Result<()> {
        if self.is_hotspot_on(iface) {
            Err(Error::Conflict(HOTSPOT_ON.into()))
        } else {
            Ok(())
        }
    }

    /// All interfaces as reported by the backend (no status decoration).
    pub(crate) async fn raw_interfaces(&self) -> Result<Vec<Interface>> {
        self.backend.interfaces().await
    }

    /// Validates `iface` and checks that it is a Wi-Fi interface. Returns the
    /// full interface list it fetched.
    pub(crate) async fn ensure_wifi_iface(&self, iface: &str) -> Result<Vec<Interface>> {
        validate_iface_name(iface)?;
        let interfaces = self.backend.interfaces().await?;
        if interfaces
            .iter()
            .any(|i| i.name == iface && i.kind == InterfaceKind::Wifi)
        {
            Ok(interfaces)
        } else {
            Err(Error::NotFound(format!("Wi-Fi interface {iface}")))
        }
    }

    /// Marks `iface` as held by a free/unfree/reconcile/hotspot step until
    /// the guard drops. Fails with [`Error::Busy`] if another step holds it
    /// or, when `block_on_connect`, if a connect is running on it.
    pub(crate) fn hold(&self, iface: &str, block_on_connect: bool) -> Result<ExclusiveGuard> {
        let mut ops = lock(&self.operations);
        if block_on_connect && ops.is_connecting(iface) {
            return Err(Error::Busy(format!(
                "a connect operation is already running on {iface}"
            )));
        }
        if !ops.exclusive.insert(iface.to_owned()) {
            return Err(Error::Busy(format!(
                "another operation is already running on {iface}"
            )));
        }
        Ok(ExclusiveGuard {
            operations: Arc::clone(&self.operations),
            iface: iface.to_owned(),
        })
    }

    fn status(&self, interface: Interface) -> InterfaceStatus {
        let operation = self.operation(&interface.name);
        let free = self.is_free(&interface.name);
        InterfaceStatus {
            interface,
            operation,
            free,
        }
    }

    /// Status of `iface` after a change. Re-reads the interfaces; if that
    /// fails (or `iface` vanished), falls back to the `before` snapshot.
    async fn fresh_status(&self, iface: &str, before: Vec<Interface>) -> Result<InterfaceStatus> {
        let find = |list: Vec<Interface>| list.into_iter().find(|i| i.name == iface);
        let interface = match self.backend.interfaces().await.ok().and_then(find) {
            Some(interface) => Some(interface),
            None => find(before),
        };
        interface
            .map(|interface| self.status(interface))
            .ok_or_else(|| Error::NotFound(format!("Wi-Fi interface {iface}")))
    }

    /// Safety rule plus persist, atomically: under one store lock, checks
    /// that another, non-free Wi-Fi/Ethernet interface in the `interfaces`
    /// snapshot is `connected` with an RFC1918 IPv4, then inserts `iface`.
    /// Two concurrent frees of different interfaces therefore can't both
    /// count the other as the remaining uplink. No `.await` happens while
    /// the lock is held.
    ///
    /// Errors: `Error::Conflict(`[`NO_OTHER_CONNECTED`]`)` if the rule
    /// fails (checked first, also without a store), [`Error::Unavailable`]
    /// without a store, [`Error::Command`] if the write fails.
    fn insert_if_safe(&self, iface: &str, interfaces: &[Interface]) -> Result<()> {
        let mut store = self.free.as_ref().map(lock);
        let other_connected = interfaces.iter().any(|i| {
            i.name != iface
                && matches!(i.kind, InterfaceKind::Wifi | InterfaceKind::Ethernet)
                && i.state == InterfaceState::Connected
                && i.ipv4.is_some_and(is_rfc1918)
                && !store.as_ref().is_some_and(|s| s.contains(&i.name))
        });
        if !other_connected {
            return Err(Error::Conflict(NO_OTHER_CONNECTED.into()));
        }
        let store = store
            .as_mut()
            .ok_or_else(|| Error::Unavailable("freeing interfaces is not configured".into()))?;
        store
            .insert(iface)
            .map(|_| ())
            .map_err(|e| Error::Command(format!("could not save free interfaces: {e}")))
    }

    fn store_remove(&self, iface: &str) -> Result<()> {
        match &self.free {
            Some(store) => lock(store)
                .remove(iface)
                .map(|_| ())
                .map_err(|e| Error::Command(format!("could not save free interfaces: {e}"))),
            None => Ok(()),
        }
    }
}

/// Releases a [`WifiService::hold`] on drop (also when the future holding it
/// is cancelled).
pub(crate) struct ExclusiveGuard {
    operations: OperationMap,
    iface: String,
}

impl Drop for ExclusiveGuard {
    fn drop(&mut self) {
        lock(&self.operations).exclusive.remove(&self.iface);
    }
}

/// While armed, restores the operation that [`WifiService::start_connect`]
/// replaced (used when unfreeing fails or the call is cancelled).
struct RestoreGuard {
    operations: OperationMap,
    iface: String,
    previous: Option<Operation>,
    armed: bool,
}

impl Drop for RestoreGuard {
    fn drop(&mut self) {
        if !self.armed {
            return;
        }
        let mut ops = lock(&self.operations);
        match self.previous.take() {
            Some(prev) => {
                ops.latest.insert(self.iface.clone(), prev);
            }
            None => {
                ops.latest.remove(&self.iface);
            }
        }
    }
}

/// Outcome of the switch: `Ok(())` or `(error, reverted)`.
type SwitchResult = std::result::Result<(), (ConnectErrorCode, bool)>;

async fn run_switch(
    backend: &dyn WifiBackend,
    iface: &str,
    req: &ConnectRequest,
    timeout: Duration,
) -> SwitchResult {
    // If we can't tell what was active, there is nothing to revert to.
    let previous = backend.active_connection(iface).await.ok().flatten();
    let failure = match backend.connect(iface, req, timeout).await {
        Ok(_) => return Ok(()),
        Err(failure) => failure,
    };
    if let Some(created) = &failure.created {
        // Best effort: a leftover profile is harmless compared to not reverting.
        let _ = backend.delete(created).await;
    }
    let reverted = match &previous {
        Some(prev) => backend.activate(iface, prev).await.is_ok(),
        None => false,
    };
    Err((failure.code, reverted))
}

/// Records the final state of an operation; if the task is dropped before
/// finishing, marks the operation `Failed` so the interface isn't stuck busy.
struct OperationGuard {
    operations: OperationMap,
    iface: String,
    done: bool,
}

impl OperationGuard {
    fn finish(&mut self, result: SwitchResult) {
        self.done = true;
        self.record(result);
    }

    fn record(&self, result: SwitchResult) {
        let mut ops = lock(&self.operations);
        if let Some(op) = ops.latest.get_mut(&self.iface) {
            match result {
                Ok(()) => {
                    op.state = OperationState::Succeeded;
                    op.error = None;
                    op.reverted = false;
                }
                Err((code, reverted)) => {
                    op.state = OperationState::Failed;
                    op.error = Some(code);
                    op.reverted = reverted;
                }
            }
        }
    }
}

impl Drop for OperationGuard {
    fn drop(&mut self) {
        if !self.done {
            self.record(Err((ConnectErrorCode::Failed, false)));
        }
    }
}

/// Normalizes a raw scan list: drops hidden networks (empty or all-NUL SSID),
/// dedupes by SSID keeping the strongest entry (`in_use` is kept if any entry
/// for that SSID is in use), and sorts by signal, strongest first (ties by
/// SSID).
pub fn normalize_scan(raw: Vec<WifiNetwork>) -> Vec<WifiNetwork> {
    let mut by_ssid: HashMap<String, WifiNetwork> = HashMap::new();
    for net in raw {
        if net.ssid.chars().all(|c| c == '\0') {
            continue;
        }
        match by_ssid.get_mut(&net.ssid) {
            Some(existing) => {
                let in_use = existing.in_use || net.in_use;
                if net.signal > existing.signal {
                    *existing = net;
                }
                existing.in_use = in_use;
            }
            None => {
                by_ssid.insert(net.ssid.clone(), net);
            }
        }
    }
    let mut list: Vec<_> = by_ssid.into_values().collect();
    list.sort_by(|a, b| b.signal.cmp(&a.signal).then_with(|| a.ssid.cmp(&b.ssid)));
    list
}
