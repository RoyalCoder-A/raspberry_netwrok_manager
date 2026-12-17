//! OpenVPN configs: upload, storage, and per-config tunnels that run as
//! transient systemd units.
//!
//! - [`sanitize`](self::sanitize) checks an uploaded `.ovpn` against an
//!   allow-list and generates the `openvpn.conf` that actually runs, with a
//!   server-owned tail (device `rvpn<id>`, no scripts, no default route, no
//!   DNS changes, socket mark [`VPN_SOCKET_MARK`], optional credentials and
//!   HTTP proxy). [`VpnStore::load`] regenerates every stored config's
//!   `openvpn.conf`, so existing configs get the current tail (running
//!   tunnels pick it up at their next restart).
//! - [`VpnStore`] keeps the configs on disk (see [`store`](self::store)).
//! - [`VpnBackend`] is the port to the process manager (systemd over D-Bus on
//!   the Pi); [`VpnService`] combines both.
//!
//! Any number of tunnels can be up at once. The desired state
//! (`autoconnect`) is persisted and re-applied by [`VpnService::reconcile`].
//!
//! This module has no HTTP, D-Bus or async-runtime dependency.

mod sanitize;
mod store;

use std::collections::{BTreeMap, HashMap, HashSet};
use std::fmt;
use std::net::Ipv4Addr;
use std::path::Path;
use std::sync::{Arc, Mutex, MutexGuard};

use serde::{Deserialize, Deserializer, Serialize};

pub use self::sanitize::{CONFIG_MAX_BYTES, VPN_SOCKET_MARK};
pub use self::store::VpnStore;
pub use crate::fsutil::LoadWarning;
pub use crate::wifi::BoxFuture;

use self::sanitize::{Sanitized, Tail, sanitize, valid_host};
use self::store::{
    AUTH_FILE, CONF_FILE, Entry, Files, PROXY_AUTH_FILE, Secret, SecretChange, StoredProxy,
};
use crate::reset::{CategoryResult, Outcome, ResetCategory};
use crate::{Error, Result};

/// Max number of stored configs (ids are `1..=MAX_CONFIGS`).
pub const MAX_CONFIGS: u8 = 16;
/// Max config name length, in characters.
pub const NAME_MAX_CHARS: usize = 64;
/// Max length of usernames and passwords (VPN and proxy), in characters.
pub const SECRET_FIELD_MAX_CHARS: usize = 256;

/// Tunnel device of config `id`: `rvpn<id>`.
pub fn device_name(id: u8) -> String {
    format!("rvpn{id}")
}

/// systemd unit of config `id`: `rpi-netmgr-vpn<id>.service`.
pub fn unit_name(id: u8) -> String {
    format!("rpi-netmgr-vpn{id}.service")
}

// ---------------------------------------------------------------------------
// Request / response types
// ---------------------------------------------------------------------------

/// HTTP proxy for reaching the VPN server (OpenVPN `http-proxy`), as sent by
/// the client. JSON: `{"host","port","username"?,"password"?}`. Username and
/// password are given together (Basic auth) or not at all. `Debug` hides the
/// password.
#[derive(Clone, PartialEq, Eq, Deserialize)]
pub struct ProxySettings {
    pub host: String,
    pub port: u16,
    #[serde(default)]
    pub username: Option<String>,
    #[serde(default)]
    pub password: Option<String>,
}

impl fmt::Debug for ProxySettings {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("ProxySettings")
            .field("host", &self.host)
            .field("port", &self.port)
            .field("username", &self.username)
            .field("password", &self.password.as_ref().map(|_| "<redacted>"))
            .finish()
    }
}

/// VPN username and password (for `auth-user-pass`).
/// JSON: `{"username","password"}`. `Debug` hides the password.
#[derive(Clone, PartialEq, Eq, Deserialize)]
pub struct Credentials {
    pub username: String,
    pub password: String,
}

impl fmt::Debug for Credentials {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("Credentials")
            .field("username", &self.username)
            .field("password", &"<redacted>")
            .finish()
    }
}

/// Body of `POST /vpn`:
/// `{"name","config","username"?,"password"?,"proxy"?:{…}}`.
/// `Debug` hides the config text (it holds keys) and the passwords.
#[derive(Clone, PartialEq, Eq, Deserialize)]
pub struct CreateVpn {
    pub name: String,
    /// The `.ovpn` text (at most [`CONFIG_MAX_BYTES`]).
    pub config: String,
    #[serde(default)]
    pub username: Option<String>,
    #[serde(default)]
    pub password: Option<String>,
    #[serde(default)]
    pub proxy: Option<ProxySettings>,
}

impl fmt::Debug for CreateVpn {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("CreateVpn")
            .field("name", &self.name)
            .field("config", &format_args!("<{} bytes>", self.config.len()))
            .field("username", &self.username)
            .field("password", &self.password.as_ref().map(|_| "<redacted>"))
            .field("proxy", &self.proxy)
            .finish()
    }
}

/// Body of `PATCH /vpn/{id}`: `{"name"?, "credentials"?: {…}|null,
/// "proxy"?: {…}|null}`.
///
/// For `credentials` and `proxy`: omitted (`None`) = unchanged,
/// `null` (`Some(None)`) = remove, an object (`Some(Some(_))`) = replace
/// completely. `name: null` counts as omitted. `Debug` hides passwords.
#[derive(Debug, Clone, Default, PartialEq, Eq, Deserialize)]
pub struct UpdateVpn {
    #[serde(default)]
    pub name: Option<String>,
    #[serde(default, deserialize_with = "double_option")]
    pub credentials: Option<Option<Credentials>>,
    #[serde(default, deserialize_with = "double_option")]
    pub proxy: Option<Option<ProxySettings>>,
}

/// A present field (even `null`) becomes `Some(_)`; with `#[serde(default)]`
/// an omitted one stays `None`.
fn double_option<'de, T, D>(deserializer: D) -> std::result::Result<Option<Option<T>>, D::Error>
where
    T: Deserialize<'de>,
    D: Deserializer<'de>,
{
    Option::<T>::deserialize(deserializer).map(Some)
}

/// Live state of a tunnel.
/// JSON: `"disconnected"` | `"connecting"` | `"connected"` | `"failed"`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum VpnState {
    Disconnected,
    Connecting,
    Connected,
    Failed,
}

/// Stored proxy as returned to clients (never the password).
/// JSON: `{"host","port","username":string|null}`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct ProxyInfo {
    pub host: String,
    pub port: u16,
    pub username: Option<String>,
}

/// A stored config with its live state. JSON:
/// `{"id","name","device","state","ipv4":string|null,"autoconnect",
/// "username":string|null,"proxy":{…}|null}`. Holds no password.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct VpnConfig {
    pub id: u8,
    pub name: String,
    /// Tunnel device, `rvpn<id>`.
    pub device: String,
    pub state: VpnState,
    /// First IPv4 address of the device, serialized as a dotted string.
    pub ipv4: Option<Ipv4Addr>,
    /// Desired state: kept up (and restarted at boot) when `true`.
    pub autoconnect: bool,
    /// VPN username if credentials are stored.
    pub username: Option<String>,
    pub proxy: Option<ProxyInfo>,
}

/// Response of `GET /vpn`: `{"openvpn_installed":bool,"configs":[…]}`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct VpnList {
    pub openvpn_installed: bool,
    pub configs: Vec<VpnConfig>,
}

/// Result of [`VpnService::create`]: `{"config":{…},"ignored":[string]}`.
/// `ignored` lists the directives removed from the upload, e.g.
/// `"line 7: redirect-gateway"`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Created {
    pub config: VpnConfig,
    pub ignored: Vec<String>,
}

// ---------------------------------------------------------------------------
// Validation
// ---------------------------------------------------------------------------

/// Name: 1–[`NAME_MAX_CHARS`] characters, no control characters, no
/// leading/trailing whitespace.
pub fn validate_name(name: &str) -> Result<()> {
    let len = name.chars().count();
    if len == 0 || len > NAME_MAX_CHARS || name.trim() != name {
        return Err(Error::InvalidInput(format!(
            "name must be 1-{NAME_MAX_CHARS} characters without leading or trailing spaces"
        )));
    }
    if name.chars().any(char::is_control) {
        return Err(Error::InvalidInput(
            "name must not contain control characters".into(),
        ));
    }
    Ok(())
}

/// Username/password: 1–[`SECRET_FIELD_MAX_CHARS`] characters, no control
/// characters (so no newlines). The message names the field, never the value.
fn validate_secret_field(field: &str, value: &str) -> Result<()> {
    let len = value.chars().count();
    if len == 0 || len > SECRET_FIELD_MAX_CHARS || value.chars().any(char::is_control) {
        return Err(Error::InvalidInput(format!(
            "{field} must be 1-{SECRET_FIELD_MAX_CHARS} characters without control characters"
        )));
    }
    Ok(())
}

/// Proxy host: a DNS name (`[A-Za-z0-9.-]`, at most 253 characters) or an
/// IP literal.
fn validate_proxy_host(host: &str) -> Result<()> {
    if valid_host(host) {
        Ok(())
    } else {
        Err(Error::InvalidInput(
            "proxy host must be a DNS name or an IP address".into(),
        ))
    }
}

/// Validated username/password pair.
struct Pair {
    username: String,
    secret: Secret,
}

/// Validates a username/password pair (`label` is "" or "proxy ").
fn pair(label: &str, username: String, password: String) -> Result<Pair> {
    validate_secret_field(&format!("{label}username"), &username)?;
    validate_secret_field(&format!("{label}password"), &password)?;
    let secret = Secret(format!("{username}\n{password}\n"));
    Ok(Pair { username, secret })
}

/// Both or neither of username and password.
fn optional_pair(
    label: &str,
    username: Option<String>,
    password: Option<String>,
) -> Result<Option<Pair>> {
    match (username, password) {
        (None, None) => Ok(None),
        (Some(u), Some(p)) => pair(label, u, p).map(Some),
        _ => Err(Error::InvalidInput(format!(
            "{label}username and password must be given together"
        ))),
    }
}

/// A validated proxy: what goes to the index, plus the auth file content.
struct ValidProxy {
    stored: StoredProxy,
    auth: Option<Secret>,
}

fn validate_proxy(p: ProxySettings) -> Result<ValidProxy> {
    validate_proxy_host(&p.host)?;
    if p.port == 0 {
        return Err(Error::InvalidInput("proxy port must be 1-65535".into()));
    }
    let auth = optional_pair("proxy ", p.username, p.password)?;
    let (username, auth) = match auth {
        Some(Pair { username, secret }) => (Some(username), Some(secret)),
        None => (None, None),
    };
    Ok(ValidProxy {
        stored: StoredProxy {
            host: p.host,
            port: p.port,
            username,
        },
        auth,
    })
}

/// Rules that combine the config with credentials and proxy.
fn check_combination(sanitized: &Sanitized, has_credentials: bool, has_proxy: bool) -> Result<()> {
    if sanitized.needs_credentials() && !has_credentials {
        return Err(Error::InvalidInput(
            "this config uses auth-user-pass: a username and password are required".into(),
        ));
    }
    if has_proxy && !sanitized.tcp_only() {
        return Err(Error::InvalidInput("HTTP proxy needs a TCP config".into()));
    }
    Ok(())
}

// ---------------------------------------------------------------------------
// Backend port
// ---------------------------------------------------------------------------

/// State of a systemd unit (its `ActiveState`). A unit that isn't loaded
/// counts as [`UnitState::Inactive`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum UnitState {
    Inactive,
    Activating,
    Active,
    Failed,
    Deactivating,
}

impl UnitState {
    /// Maps systemd's `ActiveState` string: `active`/`reloading`/
    /// `refreshing` → `Active`, `activating` → `Activating`, `deactivating`
    /// → `Deactivating`, `failed` → `Failed`, anything else (`inactive`,
    /// `maintenance`, unknown) → `Inactive`.
    pub fn from_active_state(state: &str) -> Self {
        match state {
            "active" | "reloading" | "refreshing" => Self::Active,
            "activating" => Self::Activating,
            "deactivating" => Self::Deactivating,
            "failed" => Self::Failed,
            _ => Self::Inactive,
        }
    }

    /// Whether the unit is running or starting.
    pub fn is_running(self) -> bool {
        matches!(self, Self::Active | Self::Activating)
    }
}

/// Runs `openvpn` processes (one transient systemd unit per config on the
/// Pi). Object-safe; use as `Arc<dyn VpnBackend>`. `unit` and `conf_path`
/// are always generated by [`VpnService`] (never user input). Return
/// [`Error::Unavailable`] when the process manager isn't reachable.
pub trait VpnBackend: Send + Sync {
    /// Starts `openvpn --config <conf_path>` as `unit`. Must succeed when a
    /// stopped or failed unit of that name is still loaded (reset it first).
    fn start<'a>(&'a self, unit: &'a str, conf_path: &'a Path) -> BoxFuture<'a, crate::Result<()>>;

    /// Stops `unit`. A unit that doesn't exist counts as stopped. Should
    /// return once the stop is done (or at least queued, such that a
    /// following [`Self::start`] of the same unit works).
    fn stop<'a>(&'a self, unit: &'a str) -> BoxFuture<'a, crate::Result<()>>;

    /// The unit's state; a unit that doesn't exist is
    /// [`UnitState::Inactive`].
    fn unit_state<'a>(&'a self, unit: &'a str) -> BoxFuture<'a, crate::Result<UnitState>>;

    /// Whether the `openvpn` binary is installed. Cheap and synchronous.
    fn openvpn_installed(&self) -> bool;
}

/// Maps the unit state and the device's IPv4 to the tunnel state.
fn tunnel_state(unit: UnitState, ipv4: Option<Ipv4Addr>) -> VpnState {
    match unit {
        UnitState::Active if ipv4.is_some() => VpnState::Connected,
        UnitState::Active | UnitState::Activating => VpnState::Connecting,
        UnitState::Failed => VpnState::Failed,
        UnitState::Inactive | UnitState::Deactivating => VpnState::Disconnected,
    }
}

/// First IPv4 address per interface name. Enumeration errors yield an empty
/// map. A cheap syscall (`getifaddrs`).
fn device_ipv4s() -> HashMap<String, Ipv4Addr> {
    let mut map = HashMap::new();
    for iface in if_addrs::get_if_addrs().unwrap_or_default() {
        if let if_addrs::IfAddr::V4(v4) = iface.addr {
            map.entry(iface.name).or_insert(v4.ip);
        }
    }
    map
}

// ---------------------------------------------------------------------------
// Service
// ---------------------------------------------------------------------------

/// Locks `m`, ignoring poisoning (every critical section leaves the data
/// consistent: the store only changes after a successful write).
fn lock<T>(m: &Mutex<T>) -> MutexGuard<'_, T> {
    m.lock().unwrap_or_else(|e| e.into_inner())
}

/// VPN config management on top of a [`VpnBackend`] and a [`VpnStore`].
///
/// Concurrency: per config id, `update`, `connect`, `disconnect`, `delete`
/// and a reconcile step exclude each other; a request that hits a busy id
/// fails with [`Error::Busy`] (reconcile skips it). The store mutex is never
/// held across an `.await`.
///
/// Blocking I/O: `create`, `update`, `connect`, `disconnect` and `delete`
/// write small files (up to ~2× [`CONFIG_MAX_BYTES`]) with `fsync` inline,
/// and `update` reads `source.ovpn`; `list` and `reconcile` only read
/// interface addresses. On a multi-threaded runtime this is acceptable; a
/// caller that wants to avoid it can wrap the call in
/// `tokio::task::block_in_place`.
pub struct VpnService {
    backend: Arc<dyn VpnBackend>,
    store: Mutex<VpnStore>,
    busy: Mutex<HashSet<u8>>,
}

impl fmt::Debug for VpnService {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("VpnService")
            .field("store", &*lock(&self.store))
            .field("busy", &*lock(&self.busy))
            .finish_non_exhaustive()
    }
}

/// Releases a [`VpnService::hold`] on drop (also on cancellation).
struct BusyGuard<'a> {
    busy: &'a Mutex<HashSet<u8>>,
    id: u8,
}

impl Drop for BusyGuard<'_> {
    fn drop(&mut self) {
        lock(self.busy).remove(&self.id);
    }
}

impl VpnService {
    /// Creates the service. Call [`Self::reconcile`] afterwards to apply the
    /// stored desired states.
    pub fn new(backend: Arc<dyn VpnBackend>, store: VpnStore) -> Self {
        Self {
            backend,
            store: Mutex::new(store),
            busy: Mutex::default(),
        }
    }

    /// All configs with their live state, sorted by id. A unit whose state
    /// can't be read is reported `disconnected`.
    pub async fn list(&self) -> Result<VpnList> {
        let entries = lock(&self.store).entries();
        let ipv4s = device_ipv4s();
        let mut configs = Vec::with_capacity(entries.len());
        for entry in entries {
            let unit = self
                .backend
                .unit_state(&unit_name(entry.id))
                .await
                .unwrap_or(UnitState::Inactive);
            configs.push(view(entry, unit, &ipv4s));
        }
        Ok(VpnList {
            openvpn_installed: self.backend.openvpn_installed(),
            configs,
        })
    }

    /// Id → name of every stored config (a read-only snapshot for
    /// [`crate::routing`]).
    pub fn config_names(&self) -> BTreeMap<u8, String> {
        lock(&self.store)
            .entries()
            .into_iter()
            .map(|e| (e.id, e.name))
            .collect()
    }

    /// Sanitizes and stores a new config (disconnected, `autoconnect` off)
    /// under the lowest free id.
    ///
    /// Errors: [`Error::InvalidInput`] for an invalid name, config,
    /// credentials or proxy (including a config that needs credentials
    /// without them, and a proxy with a non-TCP config);
    /// [`Error::Conflict`] for a duplicate name or when
    /// [`MAX_CONFIGS`] are stored; [`Error::Command`] if writing fails.
    pub async fn create(&self, req: CreateVpn) -> Result<Created> {
        let CreateVpn {
            name,
            config,
            username,
            password,
            proxy,
        } = req;
        validate_name(&name)?;
        let credentials = optional_pair("", username, password)?;
        let proxy = proxy.map(validate_proxy).transpose()?;
        let sanitized = sanitize(&config)?;
        drop(config);
        check_combination(&sanitized, credentials.is_some(), proxy.is_some())?;

        let entry = {
            let mut store = lock(&self.store);
            store.check_name_free(&name, None)?;
            let id = store.next_id()?;
            let conf = generate(
                &store,
                id,
                &sanitized,
                credentials.is_some(),
                proxy.as_ref().map(|p| &p.stored),
            )?;
            let entry = Entry {
                id,
                name,
                autoconnect: false,
                username: credentials.as_ref().map(|c| c.username.clone()),
                proxy: proxy.as_ref().map(|p| p.stored.clone()),
            };
            let files = Files {
                source: Some(sanitized.source()),
                conf,
                auth: secret_change(credentials.map(|c| c.secret)),
                proxy_auth: secret_change(proxy.and_then(|p| p.auth)),
            };
            store.create(entry.clone(), &files)?;
            entry
        };
        let config = self.fresh_view(entry).await;
        Ok(Created {
            config,
            ignored: sanitized.ignored,
        })
    }

    /// Renames a config and/or changes its credentials or proxy (see
    /// [`UpdateVpn`]). When credentials or proxy change, `openvpn.conf` is
    /// regenerated and a running tunnel is restarted.
    ///
    /// Errors: [`Error::NotFound`], [`Error::Busy`], [`Error::InvalidInput`]
    /// (same rules as [`Self::create`]), [`Error::Conflict`] (duplicate
    /// name), [`Error::Command`] (files), backend errors from the restart
    /// (the files are already updated then).
    pub async fn update(&self, id: u8, req: UpdateVpn) -> Result<VpnConfig> {
        let _held = self.hold(id)?;
        let UpdateVpn {
            name,
            credentials,
            proxy,
        } = req;
        if let Some(name) = &name {
            validate_name(name)?;
        }
        let credentials = credentials
            .map(|c| c.map(|c| pair("", c.username, c.password)).transpose())
            .transpose()?;
        let proxy = proxy
            .map(|p| p.map(validate_proxy).transpose())
            .transpose()?;
        let files_change = credentials.is_some() || proxy.is_some();

        let (entry, restart) = {
            let mut store = lock(&self.store);
            let current = store.get(id)?.clone();
            if let Some(name) = &name {
                store.check_name_free(name, Some(id))?;
            }
            let mut entry = current.clone();
            if let Some(name) = name {
                entry.name = name;
            }
            if !files_change {
                if entry != current {
                    store.set_entry(entry.clone())?;
                }
                (entry, false)
            } else {
                let (has_credentials, auth) = match credentials {
                    None => (current.username.is_some(), SecretChange::Keep),
                    Some(None) => (false, SecretChange::Remove),
                    Some(Some(c)) => {
                        entry.username = Some(c.username);
                        (true, SecretChange::Write(c.secret))
                    }
                };
                if !has_credentials {
                    entry.username = None;
                }
                let proxy_auth = match proxy {
                    None => {
                        if current.proxy.as_ref().is_some_and(|p| p.username.is_some()) {
                            SecretChange::Keep
                        } else {
                            SecretChange::Remove
                        }
                    }
                    Some(None) => {
                        entry.proxy = None;
                        SecretChange::Remove
                    }
                    Some(Some(p)) => {
                        entry.proxy = Some(p.stored);
                        secret_change(p.auth)
                    }
                };

                let sanitized = sanitize(&store.read_source(id)?)?;
                check_combination(&sanitized, has_credentials, entry.proxy.is_some())?;
                let conf = generate(
                    &store,
                    id,
                    &sanitized,
                    has_credentials,
                    entry.proxy.as_ref(),
                )?;
                let files = Files {
                    source: None,
                    conf,
                    auth,
                    proxy_auth,
                };
                store.update(entry.clone(), &files)?;
                (entry, true)
            }
        };

        let unit = unit_name(id);
        if restart && self.backend.unit_state(&unit).await?.is_running() {
            self.backend.stop(&unit).await?;
            self.backend.start(&unit, &self.conf_path(id)).await?;
        }
        Ok(self.fresh_view(entry).await)
    }

    /// Sets `autoconnect` (persisted) and starts the tunnel unless its unit
    /// is already running. A failed unit is restarted.
    ///
    /// Errors: [`Error::NotFound`], [`Error::Busy`], [`Error::Unavailable`]
    /// if `openvpn` isn't installed, [`Error::Command`] (index write),
    /// backend errors.
    pub async fn connect(&self, id: u8) -> Result<VpnConfig> {
        let _held = self.hold(id)?;
        lock(&self.store).get(id)?;
        if !self.backend.openvpn_installed() {
            return Err(Error::Unavailable("openvpn is not installed".into()));
        }
        let entry = self.set_autoconnect(id, true)?;
        let unit = unit_name(id);
        if !self.backend.unit_state(&unit).await?.is_running() {
            self.backend.start(&unit, &self.conf_path(id)).await?;
        }
        Ok(self.fresh_view(entry).await)
    }

    /// Clears `autoconnect` (persisted) and stops the tunnel.
    ///
    /// Errors: [`Error::NotFound`], [`Error::Busy`], [`Error::Command`]
    /// (index write), backend errors.
    pub async fn disconnect(&self, id: u8) -> Result<VpnConfig> {
        let _held = self.hold(id)?;
        let entry = self.set_autoconnect(id, false)?;
        self.backend.stop(&unit_name(id)).await?;
        Ok(self.fresh_view(entry).await)
    }

    /// Stops the tunnel, then removes the config's files and index entry.
    ///
    /// Errors: [`Error::NotFound`], [`Error::Busy`], backend errors from the
    /// stop (nothing is removed then), [`Error::Command`] (files).
    pub async fn delete(&self, id: u8) -> Result<()> {
        let _held = self.hold(id)?;
        lock(&self.store).get(id)?;
        self.backend.stop(&unit_name(id)).await?;
        lock(&self.store).remove(id)
    }

    /// Applies the stored desired states (startup and periodically):
    /// - `autoconnect` set and unit inactive (or not loaded) → start it
    ///   (only if `openvpn` is installed). Failed units are left alone, so
    ///   e.g. auth errors don't cause restart loops; the user reconnects.
    /// - `autoconnect` clear and unit active/activating → stop it.
    ///
    /// Busy ids are skipped this round. Every config is attempted; the first
    /// error is returned. Does nothing without stored configs.
    pub async fn reconcile(&self) -> Result<()> {
        let ids: Vec<u8> = lock(&self.store).entries().iter().map(|e| e.id).collect();
        let installed = !ids.is_empty() && self.backend.openvpn_installed();
        let mut first_err = None;
        for id in ids {
            let Ok(_held) = self.hold(id) else {
                continue;
            };
            // Re-read: the entry may have changed or gone since `ids`.
            let Some(autoconnect) = lock(&self.store).get(id).ok().map(|e| e.autoconnect) else {
                continue;
            };
            let unit = unit_name(id);
            let result = async {
                let state = self.backend.unit_state(&unit).await?;
                if autoconnect && installed && state == UnitState::Inactive {
                    self.backend.start(&unit, &self.conf_path(id)).await?;
                } else if !autoconnect && state.is_running() {
                    self.backend.stop(&unit).await?;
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

    /// Reset step "vpns", best effort: holds every id it can (a busy id is
    /// reported, but its unit is still stopped), stops the units of all ids
    /// `1..=MAX_CONFIGS` concurrently (stored or not; a unit that doesn't exist counts as
    /// stopped), then deletes every config directory, credentials included,
    /// and empties the index. A config is deleted even if its stop failed
    /// (the failure is reported). `removed` counts deleted configs. No std
    /// mutex is held across an `.await`.
    pub async fn reset_all(&self) -> CategoryResult {
        let mut out = Outcome::default();
        // Held while stopping and deleting, so reconcile can't restart a
        // tunnel in between.
        let mut guards = Vec::with_capacity(usize::from(MAX_CONFIGS));
        for id in 1..=MAX_CONFIGS {
            match self.hold(id) {
                Ok(g) => guards.push(g),
                Err(_) => out.problem(format!("VPN config {id}: another operation is running")),
            }
        }
        // Stopped concurrently (each stop may wait for the unit), so the
        // whole step takes about as long as the slowest stop; results are
        // folded in id order.
        let units: Vec<String> = (1..=MAX_CONFIGS).map(unit_name).collect();
        let results =
            futures_util::future::join_all(units.iter().map(|unit| self.backend.stop(unit))).await;
        for (unit, result) in units.iter().zip(results) {
            match result {
                Ok(()) => out.progressed = true,
                Err(e) => out.problem(format!("could not stop {unit}: {e}")),
            }
        }
        let (removed, errors) = lock(&self.store).remove_all();
        out.removed = u32::try_from(removed).unwrap_or(u32::MAX);
        for e in errors {
            out.problem(e);
        }
        drop(guards);
        out.into_result(ResetCategory::Vpns)
    }

    /// Marks `id` busy until the guard drops, else [`Error::Busy`].
    fn hold(&self, id: u8) -> Result<BusyGuard<'_>> {
        if !lock(&self.busy).insert(id) {
            return Err(Error::Busy(format!(
                "another operation is already running on VPN config {id}"
            )));
        }
        Ok(BusyGuard {
            busy: &self.busy,
            id,
        })
    }

    fn set_autoconnect(&self, id: u8, autoconnect: bool) -> Result<Entry> {
        let mut store = lock(&self.store);
        let mut entry = store.get(id)?.clone();
        if entry.autoconnect != autoconnect {
            entry.autoconnect = autoconnect;
            store.set_entry(entry.clone())?;
        }
        Ok(entry)
    }

    fn conf_path(&self, id: u8) -> std::path::PathBuf {
        lock(&self.store).file(id, CONF_FILE)
    }

    /// The entry with its live state. A unit state that can't be read
    /// counts as inactive.
    async fn fresh_view(&self, entry: Entry) -> VpnConfig {
        let unit = self
            .backend
            .unit_state(&unit_name(entry.id))
            .await
            .unwrap_or(UnitState::Inactive);
        view(entry, unit, &device_ipv4s())
    }
}

fn view(entry: Entry, unit: UnitState, ipv4s: &HashMap<String, Ipv4Addr>) -> VpnConfig {
    let device = device_name(entry.id);
    let ipv4 = ipv4s.get(&device).copied();
    VpnConfig {
        id: entry.id,
        name: entry.name,
        state: tunnel_state(unit, ipv4),
        ipv4: ipv4.filter(|_| unit == UnitState::Active),
        device,
        autoconnect: entry.autoconnect,
        username: entry.username,
        proxy: entry.proxy.map(|p| ProxyInfo {
            host: p.host,
            port: p.port,
            username: p.username,
        }),
    }
}

fn secret_change(secret: Option<Secret>) -> SecretChange {
    match secret {
        Some(s) => SecretChange::Write(s),
        None => SecretChange::Remove,
    }
}

/// Generates `openvpn.conf` for config `id`, referring to the auth files by
/// absolute path.
fn generate(
    store: &VpnStore,
    id: u8,
    sanitized: &Sanitized,
    has_credentials: bool,
    proxy: Option<&StoredProxy>,
) -> Result<String> {
    let path = |name: &str| {
        let p = store.file(id, name);
        p.to_str()
            .map(str::to_owned)
            .ok_or_else(|| Error::Unavailable("the VPN directory path is not valid UTF-8".into()))
    };
    let auth_file = has_credentials.then(|| path(AUTH_FILE)).transpose()?;
    let proxy_auth_file = proxy
        .filter(|p| p.username.is_some())
        .map(|_| path(PROXY_AUTH_FILE))
        .transpose()?;
    let device = device_name(id);
    sanitized.generate(&Tail {
        device: &device,
        auth_file: auth_file.as_deref(),
        proxy: proxy.map(|p| (p.host.as_str(), p.port, proxy_auth_file.as_deref())),
    })
}
