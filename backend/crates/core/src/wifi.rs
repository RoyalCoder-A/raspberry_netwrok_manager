//! Wi-Fi domain: types, input validation, the [`WifiBackend`] port and the
//! [`WifiService`] that switches networks per interface with revert-on-failure.
//!
//! This module has no HTTP, D-Bus or async-runtime dependency. Backends return
//! boxed `Send` futures ([`BoxFuture`]), and [`WifiService::start_connect`]
//! returns a [`ConnectTask`] that the caller spawns on its runtime.

use std::collections::HashMap;
use std::fmt;
use std::future::Future;
use std::net::Ipv4Addr;
use std::pin::Pin;
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::Duration;

use serde::Serialize;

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
/// `{"name","kind","state","ssid","signal","ipv4","operation":null|{…}}`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct InterfaceStatus {
    #[serde(flatten)]
    pub interface: Interface,
    pub operation: Option<Operation>,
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
}

// ---------------------------------------------------------------------------
// Service
// ---------------------------------------------------------------------------

type OperationMap = Arc<Mutex<HashMap<String, Operation>>>;

fn lock(map: &Mutex<HashMap<String, Operation>>) -> MutexGuard<'_, HashMap<String, Operation>> {
    map.lock().unwrap_or_else(|e| e.into_inner())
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
/// tracked per interface.
pub struct WifiService {
    backend: Arc<dyn WifiBackend>,
    operations: OperationMap,
    connect_timeout: Duration,
}

impl fmt::Debug for WifiService {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("WifiService")
            .field("operations", &*lock(&self.operations))
            .field("connect_timeout", &self.connect_timeout)
            .finish_non_exhaustive()
    }
}

impl WifiService {
    /// Creates a service with the default [`CONNECT_TIMEOUT`].
    pub fn new(backend: Arc<dyn WifiBackend>) -> Self {
        Self {
            backend,
            operations: Arc::default(),
            connect_timeout: CONNECT_TIMEOUT,
        }
    }

    /// All interfaces, each with its latest operation (if any).
    pub async fn interfaces(&self) -> Result<Vec<InterfaceStatus>> {
        let interfaces = self.backend.interfaces().await?;
        let ops = lock(&self.operations);
        Ok(interfaces
            .into_iter()
            .map(|interface| InterfaceStatus {
                operation: ops.get(&interface.name).cloned(),
                interface,
            })
            .collect())
    }

    /// The latest operation on `iface`, if any.
    pub fn operation(&self, iface: &str) -> Option<Operation> {
        lock(&self.operations).get(iface).cloned()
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
    /// Records a `Connecting` operation and returns its snapshot plus the
    /// task that performs the switch. The task remembers the active
    /// connection, connects (with the service's timeout) and, on failure,
    /// deletes a profile it created and re-activates the previous connection.
    /// It then records `Succeeded` or `Failed { error, reverted }`.
    ///
    /// Errors: [`Error::InvalidInput`] for a malformed name,
    /// [`Error::NotFound`] if `iface` isn't a Wi-Fi interface,
    /// [`Error::Busy`] if `iface` already has a `Connecting` operation.
    pub async fn start_connect(&self, iface: &str, req: ConnectRequest) -> Result<StartedConnect> {
        self.ensure_wifi_iface(iface).await?;

        let operation = Operation::connecting(req.ssid());
        {
            let mut ops = lock(&self.operations);
            if ops
                .get(iface)
                .is_some_and(|op| op.state == OperationState::Connecting)
            {
                return Err(Error::Busy(format!(
                    "a connect operation is already running on {iface}"
                )));
            }
            ops.insert(iface.to_owned(), operation.clone());
        }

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

    async fn ensure_wifi_iface(&self, iface: &str) -> Result<()> {
        validate_iface_name(iface)?;
        let interfaces = self.backend.interfaces().await?;
        if interfaces
            .iter()
            .any(|i| i.name == iface && i.kind == InterfaceKind::Wifi)
        {
            Ok(())
        } else {
            Err(Error::NotFound(format!("Wi-Fi interface {iface}")))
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
        if let Some(op) = ops.get_mut(&self.iface) {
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
