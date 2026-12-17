use std::{env, fmt, fs, net::SocketAddr, path::PathBuf};

use anyhow::{Context, anyhow, bail};
use rpi_netmgr_core::{device_name::advertised_name, pin::PinGuard, routing};

/// Fallback BLE local name, used when `BLE_DEVICE_NAME` is unset and the
/// hostname can't be read or has no usable characters.
pub const DEFAULT_BLE_DEVICE_NAME: &str = "rpi-netmgr";

/// Kernel hostname file (Linux). Read directly; no process is spawned.
const HOSTNAME_PATH: &str = "/proc/sys/kernel/hostname";

/// Default for `API_TOKEN_FILE`. `/var/lib/rpi-netmgr` is the systemd
/// `StateDirectory` of the unit (mode 0700).
pub const DEFAULT_API_TOKEN_FILE: &str = "/var/lib/rpi-netmgr/api-token";

/// Default for `FREE_IFACES_FILE` (inside the same `StateDirectory`).
pub const DEFAULT_FREE_IFACES_FILE: &str = "/var/lib/rpi-netmgr/free-ifaces.json";

/// Default for `VPN_DIR` (inside the same `StateDirectory`).
pub const DEFAULT_VPN_DIR: &str = "/var/lib/rpi-netmgr/vpn";

/// Default for `HOTSPOT_DIR` (inside the same `StateDirectory`).
pub const DEFAULT_HOTSPOT_DIR: &str = "/var/lib/rpi-netmgr/hotspot";

/// Default for `ROUTES_DIR` (inside the same `StateDirectory`).
pub const DEFAULT_ROUTES_DIR: &str = routing::ROUTES_DIR;

/// Whether BLE support is compiled into this binary.
pub const BLE_SUPPORTED: bool = cfg!(target_os = "linux");

/// Runtime configuration, read from environment variables.
#[derive(Debug, Clone)]
pub struct Config {
    /// `BIND_ADDR`, default `0.0.0.0:8080`.
    pub bind_addr: SocketAddr,
    /// `API_TOKEN_FILE`, default [`DEFAULT_API_TOKEN_FILE`]
    /// (`/var/lib/rpi-netmgr/api-token`). The API bearer token is loaded from
    /// this file at startup, or generated and written there (mode 0600).
    pub api_token_file: PathBuf,
    /// `FREE_IFACES_FILE`, default [`DEFAULT_FREE_IFACES_FILE`]
    /// (`/var/lib/rpi-netmgr/free-ifaces.json`). The persisted set of freed
    /// Wi-Fi interfaces.
    pub free_ifaces_file: PathBuf,
    /// `VPN_DIR`, default [`DEFAULT_VPN_DIR`] (`/var/lib/rpi-netmgr/vpn`).
    /// Stored OpenVPN configs (created with mode 0700 on first upload).
    pub vpn_dir: PathBuf,
    /// `HOTSPOT_DIR`, default [`DEFAULT_HOTSPOT_DIR`]
    /// (`/var/lib/rpi-netmgr/hotspot`). Hotspot configs (`config.json`) and
    /// the rendered firewall (`firewall.nft`), created with mode 0700.
    pub hotspot_dir: PathBuf,
    /// `ROUTES_DIR`, default [`DEFAULT_ROUTES_DIR`]
    /// (`/var/lib/rpi-netmgr/routes`). Policy routes (`routes.json`) and the
    /// rendered `routes.ip` / `routes.nft`, created with mode 0700.
    pub routes_dir: PathBuf,
    /// BLE IP discovery settings. `None` when BLE is disabled or unsupported.
    pub ble: Option<BleConfig>,
    /// `BLE_ENABLED=true` was requested on a platform without BLE support.
    /// The caller should log a warning; BLE is skipped.
    pub ble_unsupported: bool,
}

/// BLE IP discovery settings (`BLE_*` env vars).
#[derive(Debug, Clone)]
#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
pub struct BleConfig {
    /// `BLE_PIN`, validated (6–16 ASCII digits). Redacted in `Debug`.
    pub pin: BlePin,
    /// `BLE_DEVICE_NAME`. Default: the sanitized hostname (see
    /// [`advertised_name`]), or [`DEFAULT_BLE_DEVICE_NAME`] if that is unusable.
    pub device_name: String,
    /// `BLE_IFACE`, optional preferred network interface.
    pub iface: Option<String>,
}

/// A validated BLE PIN. `Debug` never prints the value.
#[derive(Clone)]
pub struct BlePin(String);

impl BlePin {
    /// Validates `pin` with the same rules as [`PinGuard::new`]. The error
    /// message never contains the PIN.
    pub fn parse(pin: &str) -> anyhow::Result<Self> {
        PinGuard::new(pin).map_err(|e| anyhow!("BLE_PIN is invalid: {e}"))?;
        Ok(Self(pin.to_owned()))
    }

    /// Builds a fresh guard for this PIN.
    #[cfg_attr(not(target_os = "linux"), allow(dead_code))]
    pub fn guard(&self) -> PinGuard {
        PinGuard::new(&self.0).expect("PIN was validated in BlePin::parse")
    }
}

impl fmt::Debug for BlePin {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("BlePin(<redacted>)")
    }
}

impl Config {
    pub fn from_env() -> anyhow::Result<Self> {
        Self::from_lookup(|key| env::var(key).ok(), read_hostname, BLE_SUPPORTED)
    }

    /// Parses the config from `lookup` (env-var name → value). `hostname`
    /// returns the raw system hostname; it is only called when BLE is enabled
    /// and `BLE_DEVICE_NAME` is unset. `ble_supported` is whether this
    /// platform can run BLE; it sets the `BLE_ENABLED` default.
    pub fn from_lookup(
        lookup: impl Fn(&str) -> Option<String>,
        hostname: impl Fn() -> Option<String>,
        ble_supported: bool,
    ) -> anyhow::Result<Self> {
        let bind_addr = lookup("BIND_ADDR")
            .unwrap_or_else(|| "0.0.0.0:8080".into())
            .parse()
            .context("BIND_ADDR must be a valid socket address, e.g. 0.0.0.0:8080")?;

        let api_token_file = match lookup("API_TOKEN_FILE") {
            Some(path) if path.trim().is_empty() => bail!("API_TOKEN_FILE must not be empty"),
            Some(path) => PathBuf::from(path),
            None => PathBuf::from(DEFAULT_API_TOKEN_FILE),
        };

        let free_ifaces_file = match lookup("FREE_IFACES_FILE") {
            Some(path) if path.trim().is_empty() => bail!("FREE_IFACES_FILE must not be empty"),
            Some(path) => PathBuf::from(path),
            None => PathBuf::from(DEFAULT_FREE_IFACES_FILE),
        };

        let vpn_dir = match lookup("VPN_DIR") {
            Some(path) if path.trim().is_empty() => bail!("VPN_DIR must not be empty"),
            Some(path) => PathBuf::from(path),
            None => PathBuf::from(DEFAULT_VPN_DIR),
        };

        let hotspot_dir = match lookup("HOTSPOT_DIR") {
            Some(path) if path.trim().is_empty() => bail!("HOTSPOT_DIR must not be empty"),
            Some(path) => PathBuf::from(path),
            None => PathBuf::from(DEFAULT_HOTSPOT_DIR),
        };

        let routes_dir = match lookup("ROUTES_DIR") {
            Some(path) if path.trim().is_empty() => bail!("ROUTES_DIR must not be empty"),
            Some(path) => PathBuf::from(path),
            None => PathBuf::from(DEFAULT_ROUTES_DIR),
        };

        let ble_enabled = match lookup("BLE_ENABLED") {
            Some(v) => parse_bool(&v).context("BLE_ENABLED must be true/false/1/0")?,
            None => ble_supported,
        };

        let (ble, ble_unsupported) = match (ble_enabled, ble_supported) {
            (false, _) => (None, false),
            (true, false) => (None, true),
            (true, true) => (Some(BleConfig::from_lookup(&lookup, &hostname)?), false),
        };

        Ok(Self {
            bind_addr,
            api_token_file,
            free_ifaces_file,
            vpn_dir,
            hotspot_dir,
            routes_dir,
            ble,
            ble_unsupported,
        })
    }
}

impl BleConfig {
    fn from_lookup(
        lookup: &impl Fn(&str) -> Option<String>,
        hostname: &impl Fn() -> Option<String>,
    ) -> anyhow::Result<Self> {
        let pin = match lookup("BLE_PIN") {
            Some(pin) => BlePin::parse(&pin)?,
            None => bail!("BLE_PIN is required when BLE is enabled (or set BLE_ENABLED=false)"),
        };

        // An explicit BLE_DEVICE_NAME is used as given; otherwise derive it
        // from the hostname so several Pis can be told apart.
        let device_name = lookup("BLE_DEVICE_NAME").unwrap_or_else(|| {
            hostname()
                .as_deref()
                .and_then(advertised_name)
                .unwrap_or_else(|| DEFAULT_BLE_DEVICE_NAME.into())
        });
        if device_name.trim().is_empty() {
            bail!("BLE_DEVICE_NAME must not be empty");
        }

        let iface = lookup("BLE_IFACE").filter(|s| !s.is_empty());

        Ok(Self {
            pin,
            device_name,
            iface,
        })
    }
}

/// Reads the raw kernel hostname from [`HOSTNAME_PATH`] with plain file I/O
/// (never a shell or external command). `None` if it can't be read.
pub fn read_hostname() -> Option<String> {
    fs::read_to_string(HOSTNAME_PATH).ok()
}

/// Strict boolean: `true`/`false` (any case) or `1`/`0`. Anything else is an error.
fn parse_bool(value: &str) -> anyhow::Result<bool> {
    match value.to_ascii_lowercase().as_str() {
        "true" | "1" => Ok(true),
        "false" | "0" => Ok(false),
        other => bail!("invalid boolean {other:?}"),
    }
}
