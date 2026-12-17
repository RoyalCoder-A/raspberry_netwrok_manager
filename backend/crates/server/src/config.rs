use std::{env, fmt, fs, net::SocketAddr};

use anyhow::{Context, anyhow, bail};
use rpi_netmgr_core::{device_name::advertised_name, pin::PinGuard};

/// Fallback BLE local name, used when `BLE_DEVICE_NAME` is unset and the
/// hostname can't be read or has no usable characters.
pub const DEFAULT_BLE_DEVICE_NAME: &str = "rpi-netmgr";

/// Kernel hostname file (Linux). Read directly; no process is spawned.
const HOSTNAME_PATH: &str = "/proc/sys/kernel/hostname";

/// Whether BLE support is compiled into this binary.
pub const BLE_SUPPORTED: bool = cfg!(target_os = "linux");

/// Runtime configuration, read from environment variables.
#[derive(Debug, Clone)]
pub struct Config {
    /// `BIND_ADDR`, default `0.0.0.0:8080`.
    pub bind_addr: SocketAddr,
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
fn read_hostname() -> Option<String> {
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

#[cfg(test)]
mod tests {
    use std::collections::HashMap;

    use super::*;

    const PIN: &str = "4815162342";

    /// Parses with no readable hostname (deterministic fallback).
    fn parse(vars: &[(&str, &str)], supported: bool) -> anyhow::Result<Config> {
        parse_with_host(vars, None, supported)
    }

    fn parse_with_host(
        vars: &[(&str, &str)],
        host: Option<&str>,
        supported: bool,
    ) -> anyhow::Result<Config> {
        let map: HashMap<String, String> = vars
            .iter()
            .map(|(k, v)| (k.to_string(), v.to_string()))
            .collect();
        Config::from_lookup(
            |k| map.get(k).cloned(),
            || host.map(str::to_owned),
            supported,
        )
    }

    fn device_name(vars: &[(&str, &str)], host: Option<&str>) -> String {
        parse_with_host(vars, host, true)
            .unwrap()
            .ble
            .expect("BLE enabled")
            .device_name
    }

    #[test]
    fn device_name_defaults_to_hostname() {
        assert_eq!(
            device_name(&[("BLE_PIN", PIN)], Some("garage-pi\n")),
            "garage-pi"
        );
    }

    #[test]
    fn device_name_hostname_is_sanitized_and_capped() {
        let name = device_name(&[("BLE_PIN", PIN)], Some("my pi!.very-long-hostname-here"));
        assert_eq!(name, "mypi.very-long-hostn");
        assert!(name.len() <= rpi_netmgr_core::device_name::MAX_ADV_NAME_LEN);
    }

    #[test]
    fn device_name_falls_back_when_hostname_unusable() {
        for host in [None, Some(""), Some("  \n"), Some("!!!")] {
            assert_eq!(
                device_name(&[("BLE_PIN", PIN)], host),
                DEFAULT_BLE_DEVICE_NAME,
                "{host:?}"
            );
        }
    }

    #[test]
    fn explicit_device_name_wins_over_hostname() {
        assert_eq!(
            device_name(
                &[("BLE_PIN", PIN), ("BLE_DEVICE_NAME", "Kitchen Pi")],
                Some("garage-pi")
            ),
            "Kitchen Pi"
        );
    }

    #[test]
    fn hostname_not_read_when_ble_disabled_or_name_set() {
        let called = std::cell::Cell::new(false);
        let host = || {
            called.set(true);
            Some("garage-pi".to_owned())
        };
        Config::from_lookup(|_| None, host, false).unwrap();
        assert!(!called.get());

        let vars: HashMap<&str, &str> = [("BLE_PIN", PIN), ("BLE_DEVICE_NAME", "x")].into();
        Config::from_lookup(|k| vars.get(k).map(|v| v.to_string()), host, true).unwrap();
        assert!(!called.get());
    }

    #[test]
    fn defaults_when_ble_unsupported() {
        let cfg = parse(&[], false).unwrap();
        assert_eq!(cfg.bind_addr, "0.0.0.0:8080".parse().unwrap());
        assert!(cfg.ble.is_none());
        assert!(!cfg.ble_unsupported);
    }

    #[test]
    fn ble_enabled_by_default_when_supported() {
        // Enabled by default → PIN is required.
        assert!(parse(&[], true).is_err());

        let cfg = parse(&[("BLE_PIN", PIN)], true).unwrap();
        let ble = cfg
            .ble
            .expect("BLE enabled by default on supported platforms");
        assert_eq!(ble.device_name, DEFAULT_BLE_DEVICE_NAME);
        assert_eq!(ble.iface, None);
        assert!(!cfg.ble_unsupported);
    }

    #[test]
    fn explicit_values() {
        let cfg = parse(
            &[
                ("BIND_ADDR", "192.168.1.20:9000"),
                ("BLE_ENABLED", "TRUE"),
                ("BLE_PIN", PIN),
                ("BLE_DEVICE_NAME", "my-pi"),
                ("BLE_IFACE", "wlan0"),
            ],
            true,
        )
        .unwrap();
        assert_eq!(cfg.bind_addr, "192.168.1.20:9000".parse().unwrap());
        let ble = cfg.ble.unwrap();
        assert_eq!(ble.device_name, "my-pi");
        assert_eq!(ble.iface.as_deref(), Some("wlan0"));
        // The validated PIN builds a working guard.
        let mut guard = ble.pin.guard();
        let now = std::time::Instant::now();
        assert!(guard.try_auth("dev", PIN.as_bytes(), now).is_ok());
    }

    #[test]
    fn empty_iface_is_unset() {
        let cfg = parse(&[("BLE_PIN", PIN), ("BLE_IFACE", "")], true).unwrap();
        assert_eq!(cfg.ble.unwrap().iface, None);
    }

    #[test]
    fn ble_disabled_needs_no_pin() {
        for v in ["false", "0", "False"] {
            let cfg = parse(&[("BLE_ENABLED", v)], true).unwrap();
            assert!(cfg.ble.is_none(), "{v}");
            assert!(!cfg.ble_unsupported);
        }
    }

    #[test]
    fn enabled_on_unsupported_platform_is_skipped() {
        let cfg = parse(&[("BLE_ENABLED", "true")], false).unwrap();
        assert!(cfg.ble.is_none());
        assert!(cfg.ble_unsupported);
    }

    #[test]
    fn ble_enabled_is_parsed_strictly() {
        for v in ["yes", "on", "", " true", "2"] {
            assert!(
                parse(&[("BLE_ENABLED", v), ("BLE_PIN", PIN)], true).is_err(),
                "{v:?}"
            );
        }
    }

    #[test]
    fn missing_pin_is_an_error() {
        let err = parse(&[("BLE_ENABLED", "1")], true).unwrap_err();
        assert!(err.to_string().contains("BLE_PIN"));
    }

    #[test]
    fn invalid_pin_is_an_error_without_leaking_it() {
        for bad in ["12345", "12345a", "abcdefgh", "12345678901234567", ""] {
            let err = parse(&[("BLE_PIN", bad)], true).unwrap_err();
            let msg = format!("{err:#}");
            assert!(msg.contains("BLE_PIN"), "{msg}");
            if !bad.is_empty() {
                assert!(!msg.contains(bad), "error leaks PIN: {msg}");
            }
        }
    }

    #[test]
    fn empty_device_name_is_an_error() {
        assert!(parse(&[("BLE_PIN", PIN), ("BLE_DEVICE_NAME", " ")], true).is_err());
    }

    #[test]
    fn invalid_bind_addr_is_an_error() {
        assert!(parse(&[("BIND_ADDR", "nope")], false).is_err());
    }

    #[test]
    fn debug_redacts_pin() {
        let cfg = parse(&[("BLE_PIN", PIN)], true).unwrap();
        let dbg = format!("{cfg:?} {:#?}", cfg.ble);
        assert!(!dbg.contains(PIN), "{dbg}");
        assert!(dbg.contains("<redacted>"));
    }
}
