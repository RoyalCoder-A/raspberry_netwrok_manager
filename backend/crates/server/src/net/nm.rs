//! NetworkManager adapter over the system D-Bus.
//!
//! No process is ever spawned: every operation is a typed D-Bus call to
//! `org.freedesktop.NetworkManager`, so user input never reaches argv or a
//! shell, and passwords never show up in `/proc/*/cmdline`. Inputs are
//! validated by [`rpi_netmgr_core::wifi::WifiService`] before they get here;
//! SSIDs and PSKs travel as typed D-Bus values (`ay` / `s`).
//!
//! The parsing helpers at the top of this file are plain functions so they
//! can be unit-tested on any platform. The D-Bus client itself
//! ([`NmBackend`]) is Linux-only.

#![cfg_attr(not(target_os = "linux"), allow(dead_code))]

use std::net::Ipv4Addr;

use rpi_netmgr_core::wifi::{ConnectErrorCode, InterfaceState};

#[cfg(target_os = "linux")]
pub use dbus::NmBackend;

// ---------------------------------------------------------------------------
// NetworkManager constants (see NetworkManager's `nm-dbus-interface.h`)
// ---------------------------------------------------------------------------

/// `NM_DEVICE_TYPE_ETHERNET`.
pub const DEVICE_TYPE_ETHERNET: u32 = 1;
/// `NM_DEVICE_TYPE_WIFI`.
pub const DEVICE_TYPE_WIFI: u32 = 2;

/// `NMDeviceState` values used here.
mod device_state {
    pub const DISCONNECTED: u32 = 30;
    pub const PREPARE: u32 = 40;
    pub const SECONDARIES: u32 = 90;
    pub const ACTIVATED: u32 = 100;
    pub const DEACTIVATING: u32 = 110;
    pub const FAILED: u32 = 120;
}

/// `NMDeviceStateReason` values used here.
mod device_reason {
    pub const NO_SECRETS: u32 = 7;
    pub const SUPPLICANT_DISCONNECT: u32 = 8;
    pub const SUPPLICANT_CONFIG_FAILED: u32 = 9;
    pub const SUPPLICANT_FAILED: u32 = 10;
    pub const SUPPLICANT_TIMEOUT: u32 = 11;
    pub const SSID_NOT_FOUND: u32 = 53;
}

/// `NMActiveConnectionState`.
mod active_state {
    pub const ACTIVATED: u32 = 2;
    pub const DEACTIVATED: u32 = 4;
}

/// `NMActiveConnectionStateReason` values used here.
mod active_reason {
    pub const CONNECT_TIMEOUT: u32 = 6;
    pub const NO_SECRETS: u32 = 9;
    pub const LOGIN_FAILED: u32 = 10;
}

/// `NM80211ApFlags` / `NM80211ApSecurityFlags` bits used here.
mod ap_flags {
    pub const PRIVACY: u32 = 0x1;
    pub const KEY_MGMT_PSK: u32 = 0x100;
    pub const KEY_MGMT_802_1X: u32 = 0x200;
    pub const KEY_MGMT_SAE: u32 = 0x400;
    pub const KEY_MGMT_OWE: u32 = 0x800;
    pub const KEY_MGMT_OWE_TM: u32 = 0x1000;
    pub const KEY_MGMT_EAP_SUITE_B_192: u32 = 0x2000;
}

/// Connection type of Wi-Fi profiles (`connection.type`).
pub const WIRELESS_TYPE: &str = "802-11-wireless";

// ---------------------------------------------------------------------------
// Pure helpers
// ---------------------------------------------------------------------------

/// Maps an `NMDeviceState` to the API's interface state.
pub fn interface_state(state: u32) -> InterfaceState {
    use device_state::*;
    match state {
        ACTIVATED => InterfaceState::Connected,
        PREPARE..=SECONDARIES => InterfaceState::Connecting,
        DISCONNECTED | DEACTIVATING | FAILED => InterfaceState::Disconnected,
        // UNKNOWN, UNMANAGED, UNAVAILABLE and anything new.
        _ => InterfaceState::Unavailable,
    }
}

/// Whether a device in `NMDeviceState` `state` has a connection that
/// `Device.Disconnect()` would tear down (preparing … activated). Devices
/// that are disconnected, deactivating, failed, unavailable or unmanaged
/// count as already disconnected.
pub fn is_active_device_state(state: u32) -> bool {
    (device_state::PREPARE..=device_state::ACTIVATED).contains(&state)
}

/// D-Bus error name NetworkManager returns from `Device.Disconnect()` when
/// the device has no active connection.
pub const ERR_NOT_ACTIVE: &str = "org.freedesktop.NetworkManager.Device.NotActive";

/// Decodes an SSID from its raw bytes. Returns `None` for non-UTF-8 SSIDs:
/// they couldn't be connected to through the API (which takes UTF-8 SSIDs),
/// so they aren't listed. Empty/hidden SSIDs are returned as is; the service
/// drops them.
pub fn ssid_from_bytes(bytes: &[u8]) -> Option<String> {
    String::from_utf8(bytes.to_vec()).ok()
}

/// Clamps an access point `Strength` (percent) to 0–100.
pub fn signal_percent(strength: u8) -> u8 {
    strength.min(100)
}

/// Whether joining an access point needs a password, from its `Flags`,
/// `WpaFlags` and `RsnFlags`. PSK, SAE and enterprise networks need one;
/// OWE ("enhanced open") networks don't; WEP (privacy without WPA/RSN) does.
pub fn ap_requires_password(flags: u32, wpa_flags: u32, rsn_flags: u32) -> bool {
    use ap_flags::*;
    let security = wpa_flags | rsn_flags;
    if security & (KEY_MGMT_PSK | KEY_MGMT_SAE | KEY_MGMT_802_1X | KEY_MGMT_EAP_SUITE_B_192) != 0 {
        return true;
    }
    if security & (KEY_MGMT_OWE | KEY_MGMT_OWE_TM) != 0 {
        return false;
    }
    flags & PRIVACY != 0
}

/// The `802-11-wireless-security.key-mgmt` to use for a new profile: `sae`
/// for WPA3-only access points (when the password is a passphrase, since SAE
/// can't use a raw hex PSK), `wpa-psk` otherwise (WPA2, and WPA2/WPA3
/// transition networks).
pub fn key_mgmt(wpa_flags: u32, rsn_flags: u32, raw_psk: bool) -> &'static str {
    use ap_flags::*;
    let psk = (wpa_flags | rsn_flags) & KEY_MGMT_PSK != 0;
    let sae = rsn_flags & KEY_MGMT_SAE != 0;
    if sae && !psk && !raw_psk {
        "sae"
    } else {
        "wpa-psk"
    }
}

/// A specific error for an `NMDeviceStateReason`, if it has one.
pub fn device_reason_code(reason: u32) -> Option<ConnectErrorCode> {
    use device_reason::*;
    match reason {
        NO_SECRETS
        | SUPPLICANT_DISCONNECT
        | SUPPLICANT_CONFIG_FAILED
        | SUPPLICANT_FAILED
        | SUPPLICANT_TIMEOUT => Some(ConnectErrorCode::WrongPassword),
        SSID_NOT_FOUND => Some(ConnectErrorCode::NotFound),
        _ => None,
    }
}

/// The error for an `NMActiveConnectionStateReason`.
pub fn active_reason_code(reason: u32) -> ConnectErrorCode {
    use active_reason::*;
    match reason {
        NO_SECRETS | LOGIN_FAILED => ConnectErrorCode::WrongPassword,
        CONNECT_TIMEOUT => ConnectErrorCode::Timeout,
        _ => ConnectErrorCode::Failed,
    }
}

/// The first valid IPv4 address from `Ip4Config.AddressData` `address`
/// entries.
pub fn first_ipv4<'a>(addresses: impl IntoIterator<Item = &'a str>) -> Option<Ipv4Addr> {
    addresses.into_iter().find_map(|a| a.parse().ok())
}

/// Outcome of an activation, as decided by [`ActivationTracker`].
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Activation {
    Activated,
    Failed(ConnectErrorCode),
}

/// Decides when an activation has finished, from the device's
/// `StateChanged(new, old, reason)` signals and the active connection's
/// `StateChanged(state, reason)` signals.
///
/// Success is only taken from the active connection reaching `ACTIVATED`
/// (the device signal could belong to another connection). Failure is the
/// active connection reaching `DEACTIVATED` or the device reaching `FAILED`.
/// The device reason is more specific (e.g. `NO_SECRETS`), so it wins over
/// the active-connection reason.
#[derive(Debug, Default)]
pub struct ActivationTracker {
    device_code: Option<ConnectErrorCode>,
}

impl ActivationTracker {
    pub fn on_device(&mut self, new_state: u32, reason: u32) -> Option<Activation> {
        if let Some(code) = device_reason_code(reason) {
            self.device_code = Some(code);
        }
        (new_state == device_state::FAILED)
            .then(|| Activation::Failed(self.device_code.unwrap_or(ConnectErrorCode::Failed)))
    }

    pub fn on_active(&mut self, state: u32, reason: u32) -> Option<Activation> {
        match state {
            active_state::ACTIVATED => Some(Activation::Activated),
            active_state::DEACTIVATED => Some(Activation::Failed(
                self.device_code
                    .unwrap_or_else(|| active_reason_code(reason)),
            )),
            _ => None,
        }
    }

    /// The best error to report when the outcome is unknown (e.g. the
    /// signal streams ended).
    pub fn fallback(&self) -> ConnectErrorCode {
        self.device_code.unwrap_or(ConnectErrorCode::Failed)
    }
}

/// The fields of a saved connection profile this adapter cares about.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct ProfileInfo {
    /// `connection.type`.
    pub kind: Option<String>,
    /// `connection.interface-name` (unset or empty = any interface).
    pub iface: Option<String>,
    /// `802-11-wireless.ssid`.
    pub ssid: Option<Vec<u8>>,
    /// `802-11-wireless.mode` (unset = infrastructure).
    pub mode: Option<String>,
    /// Whether the profile is currently active on a *different* device.
    /// Activating it here would move it and disconnect that device.
    pub active_elsewhere: bool,
}

impl ProfileInfo {
    fn bound_iface(&self) -> Option<&str> {
        self.iface.as_deref().filter(|s| !s.is_empty())
    }

    /// Whether this is a client (infrastructure) Wi-Fi profile for `ssid`
    /// usable on `iface` (bound to it, or not bound to any interface).
    pub fn matches(&self, ssid: &str, iface: &str) -> bool {
        self.kind.as_deref() == Some(WIRELESS_TYPE)
            && self.ssid.as_deref() == Some(ssid.as_bytes())
            && matches!(
                self.mode.as_deref(),
                None | Some("") | Some("infrastructure")
            )
            && self.bound_iface().is_none_or(|b| b == iface)
    }
}

/// Picks the saved profile to reuse for `ssid` on `iface`: one bound to
/// `iface` first, then an unbound one. Profiles active on another device are
/// never picked (the caller creates a new interface-bound profile instead).
/// Returns its index.
pub fn choose_profile(profiles: &[ProfileInfo], ssid: &str, iface: &str) -> Option<usize> {
    let matching = || {
        profiles
            .iter()
            .enumerate()
            .filter(|(_, p)| p.matches(ssid, iface) && !p.active_elsewhere)
    };
    matching()
        .find(|(_, p)| p.bound_iface() == Some(iface))
        .or_else(|| matching().next())
        .map(|(i, _)| i)
}

/// Older profiles to delete after a new profile for `ssid` was activated on
/// `iface`: only those bound to `iface` (they can't be active elsewhere).
/// Unbound profiles are left alone.
pub fn stale_profiles(profiles: &[ProfileInfo], ssid: &str, iface: &str) -> Vec<usize> {
    profiles
        .iter()
        .enumerate()
        .filter(|(_, p)| p.matches(ssid, iface) && p.bound_iface() == Some(iface))
        .map(|(i, _)| i)
        .collect()
}

/// A setting value in a new connection profile. Deliberately not `Debug`:
/// it may hold the PSK.
#[derive(Clone, PartialEq, Eq)]
pub enum SettingValue {
    Str(String),
    Bytes(Vec<u8>),
    Bool(bool),
}

/// `(section, [(key, value)])` pairs of a connection profile.
pub type ProfileSettings = Vec<(&'static str, Vec<(&'static str, SettingValue)>)>;

/// Security parameters for a new profile.
pub struct NewProfileSecurity<'a> {
    pub key_mgmt: &'static str,
    pub psk: &'a str,
}

/// Settings of a new interface-bound, autoconnecting client profile.
/// NetworkManager completes the rest (uuid, …) in `AddAndActivateConnection`.
pub fn new_profile_settings(
    iface: &str,
    ssid: &str,
    security: Option<NewProfileSecurity<'_>>,
) -> ProfileSettings {
    use SettingValue::*;
    let mut settings: ProfileSettings = vec![
        (
            "connection",
            vec![
                ("type", Str(WIRELESS_TYPE.into())),
                ("id", Str(format!("{ssid} ({iface})"))),
                ("interface-name", Str(iface.into())),
                ("autoconnect", Bool(true)),
            ],
        ),
        (
            WIRELESS_TYPE,
            vec![
                ("ssid", Bytes(ssid.as_bytes().to_vec())),
                ("mode", Str("infrastructure".into())),
            ],
        ),
        ("ipv4", vec![("method", Str("auto".into()))]),
        ("ipv6", vec![("method", Str("auto".into()))]),
    ];
    if let Some(sec) = security {
        settings.push((
            "802-11-wireless-security",
            vec![
                ("key-mgmt", Str(sec.key_mgmt.into())),
                ("psk", Str(sec.psk.into())),
            ],
        ));
    }
    settings
}

/// Whether `path` is a NetworkManager settings-connection object path (the
/// only kind of [`rpi_netmgr_core::wifi::ConnRef`] this adapter hands out).
pub fn is_settings_path(path: &str) -> bool {
    const PREFIX: &str = "/org/freedesktop/NetworkManager/Settings/";
    path.strip_prefix(PREFIX).is_some_and(|rest| {
        !rest.is_empty() && rest.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_')
    })
}

// ---------------------------------------------------------------------------
// D-Bus client (Linux)
// ---------------------------------------------------------------------------

#[cfg(target_os = "linux")]
mod dbus {
    use std::collections::{HashMap, HashSet};
    use std::time::Duration;

    use futures::StreamExt;
    use futures::future::join_all;
    use rpi_netmgr_core::{
        Error, Result,
        wifi::{
            BoxFuture, ConnRef, ConnectErrorCode, ConnectFailure, ConnectRequest, Connected,
            Interface, InterfaceKind, WifiBackend, WifiNetwork,
        },
    };
    use tokio::sync::Mutex;
    use zbus::{
        Connection, ObjectPath, OwnedObjectPath, OwnedVariant, Variant,
        fdo::{self, PropertiesProxy},
        names::InterfaceName,
        proxy::CacheProperties,
    };

    use super::{
        Activation, ActivationTracker, DEVICE_TYPE_ETHERNET, DEVICE_TYPE_WIFI, ERR_NOT_ACTIVE,
        NewProfileSecurity, ProfileInfo, ProfileSettings, SettingValue, ap_requires_password,
        choose_profile, first_ipv4, interface_state, is_active_device_state, is_settings_path,
        key_mgmt, new_profile_settings, signal_percent, ssid_from_bytes, stale_profiles,
    };

    const NM_SERVICE: &str = "org.freedesktop.NetworkManager";
    /// The "no object" path NetworkManager uses.
    const NO_OBJECT: &str = "/";
    /// How long to wait for a requested scan to finish.
    const SCAN_WAIT: Duration = Duration::from_secs(5);
    const SCAN_POLL: Duration = Duration::from_millis(250);

    mod manager {
        use std::collections::HashMap;
        use zbus::{ObjectPath, OwnedObjectPath, Variant, proxy};

        #[proxy(
            interface = "org.freedesktop.NetworkManager",
            default_service = "org.freedesktop.NetworkManager",
            default_path = "/org/freedesktop/NetworkManager"
        )]
        pub trait NetworkManager {
            fn get_devices(&self) -> zbus::Result<Vec<OwnedObjectPath>>;

            fn activate_connection(
                &self,
                connection: &ObjectPath<'_>,
                device: &ObjectPath<'_>,
                specific_object: &ObjectPath<'_>,
            ) -> zbus::Result<OwnedObjectPath>;

            fn add_and_activate_connection(
                &self,
                connection: HashMap<&str, HashMap<&str, Variant<'_>>>,
                device: &ObjectPath<'_>,
                specific_object: &ObjectPath<'_>,
            ) -> zbus::Result<(OwnedObjectPath, OwnedObjectPath)>;
        }

        #[proxy(
            interface = "org.freedesktop.NetworkManager.Settings",
            default_service = "org.freedesktop.NetworkManager",
            default_path = "/org/freedesktop/NetworkManager/Settings"
        )]
        pub trait Settings {
            fn list_connections(&self) -> zbus::Result<Vec<OwnedObjectPath>>;
        }
    }

    mod device {
        use std::collections::HashMap;
        use zbus::{OwnedObjectPath, OwnedVariant, Variant, proxy};

        #[proxy(
            interface = "org.freedesktop.NetworkManager.Device",
            default_service = "org.freedesktop.NetworkManager"
        )]
        pub trait Device {
            #[zbus(property(emits_changed_signal = "false"))]
            fn interface(&self) -> zbus::Result<String>;
            #[zbus(property(emits_changed_signal = "false"))]
            fn device_type(&self) -> zbus::Result<u32>;
            #[zbus(property(emits_changed_signal = "false"))]
            fn state(&self) -> zbus::Result<u32>;
            #[zbus(property(emits_changed_signal = "false"))]
            fn ip4_config(&self) -> zbus::Result<OwnedObjectPath>;
            #[zbus(property(emits_changed_signal = "false"))]
            fn active_connection(&self) -> zbus::Result<OwnedObjectPath>;
            /// Writes the (runtime-only) `Autoconnect` property.
            #[zbus(property(emits_changed_signal = "false"))]
            fn set_autoconnect(&self, value: bool) -> zbus::Result<()>;

            fn disconnect(&self) -> zbus::Result<()>;

            #[zbus(signal)]
            fn state_changed(
                &self,
                new_state: u32,
                old_state: u32,
                reason: u32,
            ) -> zbus::Result<()>;
        }

        #[proxy(
            interface = "org.freedesktop.NetworkManager.Device.Wireless",
            default_service = "org.freedesktop.NetworkManager"
        )]
        pub trait Wireless {
            fn request_scan(&self, options: HashMap<&str, Variant<'_>>) -> zbus::Result<()>;
            fn get_all_access_points(&self) -> zbus::Result<Vec<OwnedObjectPath>>;
            #[zbus(property(emits_changed_signal = "false"))]
            fn active_access_point(&self) -> zbus::Result<OwnedObjectPath>;
            #[zbus(property(emits_changed_signal = "false"))]
            fn last_scan(&self) -> zbus::Result<i64>;
        }

        #[proxy(
            interface = "org.freedesktop.NetworkManager.AccessPoint",
            default_service = "org.freedesktop.NetworkManager"
        )]
        pub trait AccessPoint {
            #[zbus(property(emits_changed_signal = "false"))]
            fn ssid(&self) -> zbus::Result<Vec<u8>>;
            #[zbus(property(emits_changed_signal = "false"))]
            fn strength(&self) -> zbus::Result<u8>;
            #[zbus(property(emits_changed_signal = "false"))]
            fn flags(&self) -> zbus::Result<u32>;
            #[zbus(property(emits_changed_signal = "false"))]
            fn wpa_flags(&self) -> zbus::Result<u32>;
            #[zbus(property(emits_changed_signal = "false"))]
            fn rsn_flags(&self) -> zbus::Result<u32>;
        }

        #[proxy(
            interface = "org.freedesktop.NetworkManager.IP4Config",
            default_service = "org.freedesktop.NetworkManager"
        )]
        pub trait Ip4Config {
            #[zbus(property(emits_changed_signal = "false"))]
            fn address_data(&self) -> zbus::Result<Vec<HashMap<String, OwnedVariant>>>;
        }
    }

    mod connection {
        use std::collections::HashMap;
        use zbus::{OwnedObjectPath, OwnedVariant, proxy};

        #[proxy(
            interface = "org.freedesktop.NetworkManager.Settings.Connection",
            default_service = "org.freedesktop.NetworkManager"
        )]
        pub trait SettingsConnection {
            fn get_settings(&self) -> zbus::Result<HashMap<String, HashMap<String, OwnedVariant>>>;
            fn delete(&self) -> zbus::Result<()>;
        }

        #[proxy(
            interface = "org.freedesktop.NetworkManager.Connection.Active",
            default_service = "org.freedesktop.NetworkManager"
        )]
        pub trait ActiveConnection {
            #[zbus(property(emits_changed_signal = "false"))]
            fn connection(&self) -> zbus::Result<OwnedObjectPath>;
            #[zbus(property(emits_changed_signal = "false"))]
            fn state(&self) -> zbus::Result<u32>;

            #[zbus(signal)]
            fn state_changed(&self, state: u32, reason: u32) -> zbus::Result<()>;
        }
    }

    use connection::{ActiveConnectionProxy, SettingsConnectionProxy};
    use device::{AccessPointProxy, DeviceProxy, Ip4ConfigProxy, WirelessProxy};
    use manager::{NetworkManagerProxy, SettingsProxy};

    /// Builds an uncached proxy of type `$ty` for `$path`.
    macro_rules! proxy_at {
        ($ty:ident, $conn:expr, $path:expr) => {
            $ty::builder($conn)
                .destination(NM_SERVICE)
                .path($path)
                .cache_properties(CacheProperties::No)
                .build()
        };
    }

    /// Whether a D-Bus error means NetworkManager (or the bus) isn't there.
    fn is_unreachable(err: &zbus::Error) -> bool {
        match err {
            zbus::Error::InputOutput(_) | zbus::Error::Address(_) | zbus::Error::Handshake(_) => {
                true
            }
            zbus::Error::FDO(e) => matches!(
                **e,
                fdo::Error::ServiceUnknown(_)
                    | fdo::Error::NameHasNoOwner(_)
                    | fdo::Error::NoServer(_)
                    | fdo::Error::Disconnected(_)
            ),
            _ => false,
        }
    }

    /// A Wi-Fi access point as read over D-Bus.
    struct AccessPoint {
        path: OwnedObjectPath,
        ssid: Vec<u8>,
        strength: u8,
        flags: u32,
        wpa_flags: u32,
        rsn_flags: u32,
    }

    /// A NetworkManager device as read over D-Bus.
    struct DeviceInfo {
        path: OwnedObjectPath,
        name: String,
        kind: u32,
    }

    /// [`WifiBackend`] on NetworkManager. Connects to the system bus lazily
    /// and reconnects after the bus or NetworkManager went away.
    #[derive(Debug, Default)]
    pub struct NmBackend {
        conn: Mutex<Option<Connection>>,
    }

    impl NmBackend {
        pub fn new() -> Self {
            Self::default()
        }

        async fn connection(&self) -> Result<Connection> {
            let mut cached = self.conn.lock().await;
            if let Some(conn) = cached.as_ref() {
                return Ok(conn.clone());
            }
            let conn = Connection::system().await.map_err(|e| {
                tracing::warn!(error = %e, "cannot connect to the system D-Bus");
                Error::Unavailable("system D-Bus is not reachable".into())
            })?;
            *cached = Some(conn.clone());
            Ok(conn)
        }

        /// Converts a D-Bus error, dropping the cached connection if the bus
        /// went away.
        async fn map_err(&self, err: zbus::Error) -> Error {
            if is_unreachable(&err) {
                tracing::warn!(error = %err, "NetworkManager is not reachable");
                if matches!(err, zbus::Error::InputOutput(_)) {
                    *self.conn.lock().await = None;
                }
                Error::Unavailable("NetworkManager is not reachable".into())
            } else {
                Error::Command(format!("NetworkManager D-Bus call failed: {err}"))
            }
        }

        async fn with_conn<T, F, Fut>(&self, f: F) -> Result<T>
        where
            F: FnOnce(Connection) -> Fut,
            Fut: Future<Output = zbus::Result<T>>,
        {
            let conn = self.connection().await?;
            match f(conn).await {
                Ok(v) => Ok(v),
                Err(e) => Err(self.map_err(e).await),
            }
        }

        async fn interfaces_impl(&self) -> Result<Vec<Interface>> {
            self.with_conn(|conn| async move {
                let devices = devices(&conn).await?;
                let reads = devices
                    .iter()
                    .map(|d| read_interface(&conn, d))
                    .collect::<Vec<_>>();
                let mut out = Vec::with_capacity(devices.len());
                for res in join_all(reads).await {
                    match res {
                        Ok(iface) => out.push(iface),
                        // A device vanishing mid-read (e.g. USB dongle pulled)
                        // shouldn't fail the whole listing.
                        Err(e) if !is_unreachable(&e) => {
                            tracing::debug!(error = %e, "skipping device");
                        }
                        Err(e) => return Err(e),
                    }
                }
                Ok(out)
            })
            .await
        }

        async fn scan_impl(&self, iface: &str) -> Result<Vec<WifiNetwork>> {
            let conn = self.connection().await?;
            let device = match find_wifi_device(&conn, iface).await {
                Ok(Some(d)) => d,
                Ok(None) => return Err(Error::NotFound(format!("Wi-Fi interface {iface}"))),
                Err(e) => return Err(self.map_err(e).await),
            };
            let result: zbus::Result<Vec<WifiNetwork>> = async {
                let wireless = proxy_at!(WirelessProxy, &conn, device.path.clone()).await?;
                request_scan_and_wait(&wireless).await;
                let active_ap = wireless.active_access_point().await?;
                let aps = access_points(&conn, &wireless).await?;
                Ok(aps
                    .into_iter()
                    .filter_map(|ap| {
                        Some(WifiNetwork {
                            ssid: ssid_from_bytes(&ap.ssid)?,
                            signal: signal_percent(ap.strength),
                            secure: ap_requires_password(ap.flags, ap.wpa_flags, ap.rsn_flags),
                            in_use: ap.path == active_ap,
                        })
                    })
                    .collect())
            }
            .await;
            match result {
                Ok(v) => Ok(v),
                Err(e) => Err(self.map_err(e).await),
            }
        }

        async fn active_connection_impl(&self, iface: &str) -> Result<Option<ConnRef>> {
            let iface = iface.to_owned();
            self.with_conn(|conn| async move {
                let Some(device) = find_device(&conn, &iface, None).await? else {
                    return Ok(None);
                };
                let dev = proxy_at!(DeviceProxy, &conn, device.path.clone()).await?;
                let ac_path = dev.active_connection().await?;
                if ac_path.as_str() == NO_OBJECT {
                    return Ok(None);
                }
                let ac = proxy_at!(ActiveConnectionProxy, &conn, ac_path).await?;
                let settings = ac.connection().await?;
                Ok((settings.as_str() != NO_OBJECT).then(|| ConnRef::new(settings.as_str())))
            })
            .await
        }

        async fn activate_impl(&self, iface: &str, conn_ref: &ConnRef) -> Result<()> {
            let settings = settings_path(conn_ref)?;
            let conn = self.connection().await?;
            let device = match find_wifi_device(&conn, iface).await {
                Ok(Some(d)) => d,
                Ok(None) => return Err(Error::NotFound(format!("Wi-Fi interface {iface}"))),
                Err(e) => return Err(self.map_err(e).await),
            };
            let res = async {
                let nm = proxy_at!(NetworkManagerProxy, &conn, NM_PATH).await?;
                nm.activate_connection(&settings, &device.path, &no_object())
                    .await
            }
            .await;
            match res {
                Ok(_) => Ok(()),
                Err(e) => Err(self.map_err(e).await),
            }
        }

        async fn delete_impl(&self, conn_ref: &ConnRef) -> Result<()> {
            let settings = settings_path(conn_ref)?.into_owned();
            self.with_conn(|conn| async move {
                proxy_at!(SettingsConnectionProxy, &conn, settings)
                    .await?
                    .delete()
                    .await
            })
            .await
        }

        /// Finds the Wi-Fi device `iface` and returns a proxy for it.
        /// `NotFound` if there is none.
        async fn wifi_device_proxy(
            &self,
            conn: &Connection,
            iface: &str,
        ) -> Result<DeviceProxy<'static>> {
            let device = match find_wifi_device(conn, iface).await {
                Ok(Some(d)) => d,
                Ok(None) => return Err(Error::NotFound(format!("Wi-Fi interface {iface}"))),
                Err(e) => return Err(self.map_err(e).await),
            };
            match proxy_at!(DeviceProxy, conn, device.path).await {
                Ok(p) => Ok(p),
                Err(e) => Err(self.map_err(e).await),
            }
        }

        async fn set_autoconnect_impl(&self, iface: &str, enabled: bool) -> Result<()> {
            let conn = self.connection().await?;
            let dev = self.wifi_device_proxy(&conn, iface).await?;
            match dev.set_autoconnect(enabled).await {
                Ok(()) => Ok(()),
                Err(e) => Err(self.map_err(e).await),
            }
        }

        async fn disconnect_impl(&self, iface: &str) -> Result<()> {
            let conn = self.connection().await?;
            let dev = self.wifi_device_proxy(&conn, iface).await?;
            let state = match dev.state().await {
                Ok(s) => s,
                Err(e) => return Err(self.map_err(e).await),
            };
            if !is_active_device_state(state) {
                return Ok(());
            }
            let err = match dev.disconnect().await {
                Ok(()) => return Ok(()),
                Err(e) => e,
            };
            if matches!(&err, zbus::Error::MethodError(name, _, _) if name.as_str() == ERR_NOT_ACTIVE)
            {
                return Ok(());
            }
            // The connection may have gone down by itself in the meantime.
            if !is_unreachable(&err)
                && let Ok(state) = dev.state().await
                && !is_active_device_state(state)
            {
                return Ok(());
            }
            Err(self.map_err(err).await)
        }

        /// Runs the whole connect; records a profile it created in `created`
        /// as soon as it exists, so the caller can report it even when this
        /// future is cancelled by the timeout.
        async fn connect_impl(
            &self,
            iface: &str,
            req: &ConnectRequest,
            created: &mut Option<OwnedObjectPath>,
        ) -> std::result::Result<OwnedObjectPath, ConnectErrorCode> {
            let conn = self
                .connection()
                .await
                .map_err(|_| ConnectErrorCode::Failed)?;
            let fail = |what: &'static str| {
                move |e: zbus::Error| {
                    tracing::warn!(error = %e, "connect: {what} failed");
                    ConnectErrorCode::Failed
                }
            };

            let device = find_wifi_device(&conn, iface)
                .await
                .map_err(fail("device lookup"))?
                .ok_or(ConnectErrorCode::Failed)?;
            let dev = proxy_at!(DeviceProxy, &conn, device.path.clone())
                .await
                .map_err(fail("device proxy"))?;
            // Subscribe before activating so no state change is missed.
            let mut dev_events = dev
                .receive_state_changed()
                .await
                .map_err(fail("device signal subscription"))?;

            let wireless = proxy_at!(WirelessProxy, &conn, device.path.clone())
                .await
                .map_err(fail("wireless proxy"))?;
            // The strongest access point with this SSID, if NetworkManager
            // has seen one. Otherwise NetworkManager looks for it itself.
            let ap = access_points(&conn, &wireless)
                .await
                .unwrap_or_default()
                .into_iter()
                .filter(|ap| ap.ssid == req.ssid().as_bytes())
                .max_by_key(|ap| ap.strength);
            let specific = ap
                .as_ref()
                .map(|ap| ap.path.clone())
                .unwrap_or_else(no_object_owned);

            let profiles = saved_profiles(&conn)
                .await
                .map_err(fail("listing profiles"))?;
            let infos: Vec<ProfileInfo> = profiles.iter().map(|(_, i)| i.clone()).collect();
            let nm = proxy_at!(NetworkManagerProxy, &conn, NM_PATH)
                .await
                .map_err(fail("manager proxy"))?;

            let reuse = match req.password() {
                // With a password, always create a new profile: a wrong
                // password must not overwrite a working saved profile.
                Some(_) => None,
                // Never take over a profile that is up on another device
                // (e.g. wlan1): that would disconnect it. Then a new
                // interface-bound profile is created below instead.
                None => {
                    let busy = settings_active_elsewhere(&conn, iface)
                        .await
                        .map_err(fail("reading active connections"))?;
                    choose_profile(&mark_active_elsewhere(&profiles, &busy), req.ssid(), iface)
                }
            };
            let (settings_path, ac_path) = match reuse {
                Some(i) => {
                    let path = profiles[i].0.clone();
                    let ac = nm
                        .activate_connection(&path, &device.path, &specific)
                        .await
                        .map_err(fail("ActivateConnection"))?;
                    (path, ac)
                }
                None => {
                    let security = req.password().map(|p| NewProfileSecurity {
                        key_mgmt: key_mgmt(
                            ap.as_ref().map_or(0, |a| a.wpa_flags),
                            ap.as_ref().map_or(0, |a| a.rsn_flags),
                            p.is_raw_psk(),
                        ),
                        psk: p.expose(),
                    });
                    let settings = new_profile_settings(iface, req.ssid(), security);
                    let (path, ac) = nm
                        .add_and_activate_connection(to_dbus(&settings), &device.path, &specific)
                        .await
                        .map_err(fail("AddAndActivateConnection"))?;
                    *created = Some(path.clone());
                    (path, ac)
                }
            };

            let mut tracker = ActivationTracker::default();
            let ac = proxy_at!(ActiveConnectionProxy, &conn, ac_path)
                .await
                .map_err(fail("active connection proxy"))?;
            let mut ac_events = ac
                .receive_state_changed()
                .await
                .map_err(fail("active connection signal subscription"))?;
            // The state may have changed before the subscription.
            if let Ok(state) = ac.state().await
                && let Some(outcome) = tracker.on_active(state, 0)
            {
                return finish(outcome, settings_path);
            }

            let outcome = loop {
                tokio::select! {
                    Some(sig) = dev_events.next() => {
                        if let Ok(args) = sig.args()
                            && let Some(o) = tracker.on_device(*args.new_state(), *args.reason())
                        {
                            break o;
                        }
                    }
                    Some(sig) = ac_events.next() => {
                        if let Ok(args) = sig.args()
                            && let Some(o) = tracker.on_active(*args.state(), *args.reason())
                        {
                            break o;
                        }
                    }
                    else => break Activation::Failed(tracker.fallback()),
                }
            };
            let result = finish(outcome, settings_path);
            if let (Ok(path), Some(_)) = (&result, created.as_ref()) {
                // The new profile works: remove older profiles for this SSID
                // bound to this interface. Best effort.
                for i in stale_profiles(&infos, req.ssid(), iface) {
                    let old = &profiles[i].0;
                    if old != path
                        && let Ok(p) = proxy_at!(SettingsConnectionProxy, &conn, old.clone()).await
                        && let Err(e) = p.delete().await
                    {
                        tracing::debug!(error = %e, "could not delete stale profile");
                    }
                }
            }
            result
        }
    }

    const NM_PATH: &str = "/org/freedesktop/NetworkManager";

    fn no_object() -> ObjectPath<'static> {
        ObjectPath::try_from(NO_OBJECT).expect("valid object path")
    }

    fn no_object_owned() -> OwnedObjectPath {
        no_object().into()
    }

    fn finish(
        outcome: Activation,
        settings: OwnedObjectPath,
    ) -> std::result::Result<OwnedObjectPath, ConnectErrorCode> {
        match outcome {
            Activation::Activated => Ok(settings),
            Activation::Failed(code) => Err(code),
        }
    }

    /// Validates a [`ConnRef`] handed back by the service.
    fn settings_path(conn: &ConnRef) -> Result<ObjectPath<'_>> {
        if !is_settings_path(conn.as_str()) {
            return Err(Error::InvalidInput("invalid connection reference".into()));
        }
        ObjectPath::try_from(conn.as_str())
            .map_err(|_| Error::InvalidInput("invalid connection reference".into()))
    }

    fn to_dbus(settings: &ProfileSettings) -> HashMap<&str, HashMap<&str, Variant<'_>>> {
        settings
            .iter()
            .map(|(section, values)| {
                let values = values
                    .iter()
                    .map(|(key, value)| {
                        let v = match value {
                            SettingValue::Str(s) => Variant::from(s.as_str()),
                            SettingValue::Bytes(b) => Variant::from(b.clone()),
                            SettingValue::Bool(b) => Variant::from(*b),
                        };
                        (*key, v)
                    })
                    .collect();
                (*section, values)
            })
            .collect()
    }

    async fn devices(conn: &Connection) -> zbus::Result<Vec<DeviceInfo>> {
        let nm = proxy_at!(NetworkManagerProxy, conn, NM_PATH).await?;
        let paths = nm.get_devices().await?;
        let reads = paths.into_iter().map(|path| async move {
            let dev = proxy_at!(DeviceProxy, conn, path.clone()).await?;
            Ok::<_, zbus::Error>(DeviceInfo {
                name: dev.interface().await?,
                kind: dev.device_type().await?,
                path,
            })
        });
        let mut out = Vec::new();
        for res in join_all(reads).await {
            match res {
                Ok(d) if d.kind == DEVICE_TYPE_WIFI || d.kind == DEVICE_TYPE_ETHERNET => {
                    out.push(d)
                }
                Ok(_) => {}
                Err(e) if is_unreachable(&e) => return Err(e),
                Err(e) => tracing::debug!(error = %e, "skipping device"),
            }
        }
        Ok(out)
    }

    async fn find_device(
        conn: &Connection,
        iface: &str,
        kind: Option<u32>,
    ) -> zbus::Result<Option<DeviceInfo>> {
        Ok(devices(conn)
            .await?
            .into_iter()
            .find(|d| d.name == iface && kind.is_none_or(|k| d.kind == k)))
    }

    async fn find_wifi_device(conn: &Connection, iface: &str) -> zbus::Result<Option<DeviceInfo>> {
        find_device(conn, iface, Some(DEVICE_TYPE_WIFI)).await
    }

    async fn read_interface(conn: &Connection, device: &DeviceInfo) -> zbus::Result<Interface> {
        let dev = proxy_at!(DeviceProxy, conn, device.path.clone()).await?;
        let state = dev.state().await?;
        let ip4 = dev.ip4_config().await?;
        let ipv4 = if ip4.as_str() == NO_OBJECT {
            None
        } else {
            let cfg = proxy_at!(Ip4ConfigProxy, conn, ip4).await?;
            let data = cfg.address_data().await.unwrap_or_default();
            let addrs: Vec<String> = data
                .into_iter()
                .filter_map(|mut entry| String::try_from(entry.remove("address")?).ok())
                .collect();
            first_ipv4(addrs.iter().map(String::as_str))
        };
        let (kind, ssid, signal) = if device.kind == DEVICE_TYPE_WIFI {
            let wireless = proxy_at!(WirelessProxy, conn, device.path.clone()).await?;
            let ap_path = wireless.active_access_point().await?;
            if ap_path.as_str() == NO_OBJECT {
                (InterfaceKind::Wifi, None, None)
            } else {
                let ap = proxy_at!(AccessPointProxy, conn, ap_path).await?;
                let ssid = ap.ssid().await.ok().and_then(|b| ssid_from_bytes(&b));
                let signal = ap.strength().await.ok().map(signal_percent);
                (InterfaceKind::Wifi, ssid, signal)
            }
        } else {
            (InterfaceKind::Ethernet, None, None)
        };
        Ok(Interface {
            name: device.name.clone(),
            kind,
            state: interface_state(state),
            ssid,
            signal,
            ipv4,
        })
    }

    /// Requests a scan and waits (bounded) until `LastScan` changes. A
    /// refused scan request (e.g. one is already running, or rate-limited)
    /// isn't an error: the current list is returned.
    async fn request_scan_and_wait(wireless: &WirelessProxy<'_>) {
        let before = wireless.last_scan().await.ok();
        if let Err(e) = wireless.request_scan(HashMap::new()).await {
            tracing::debug!(error = %e, "RequestScan refused; using cached results");
            return;
        }
        let deadline = tokio::time::Instant::now() + SCAN_WAIT;
        while tokio::time::Instant::now() < deadline {
            tokio::time::sleep(SCAN_POLL).await;
            match wireless.last_scan().await {
                Ok(now) if Some(now) != before => return,
                Ok(_) => {}
                Err(_) => return,
            }
        }
    }

    const AP_INTERFACE: &str = "org.freedesktop.NetworkManager.AccessPoint";

    /// All access points of a Wi-Fi device, with one `Properties.GetAll`
    /// call per access point (uncached proxies).
    async fn access_points(
        conn: &Connection,
        wireless: &WirelessProxy<'_>,
    ) -> zbus::Result<Vec<AccessPoint>> {
        let paths = wireless.get_all_access_points().await?;
        let reads = paths.into_iter().map(|path| async move {
            let props = proxy_at!(PropertiesProxy, conn, path.clone()).await?;
            let all = props
                .get_all(InterfaceName::from_static_str(AP_INTERFACE)?)
                .await?;
            Ok::<_, zbus::Error>(access_point_from_props(path, all))
        });
        // Access points come and go during a scan; skip the ones that vanish
        // (call failed) or come back incomplete.
        Ok(join_all(reads)
            .await
            .into_iter()
            .filter_map(|r| r.ok().flatten())
            .collect())
    }

    /// Builds an [`AccessPoint`] from its `GetAll` properties. `None` if a
    /// field is missing or has the wrong type.
    fn access_point_from_props(
        path: OwnedObjectPath,
        mut props: HashMap<String, OwnedVariant>,
    ) -> Option<AccessPoint> {
        let mut take = |key: &str| props.remove(key);
        Some(AccessPoint {
            ssid: Vec::<u8>::try_from(take("Ssid")?).ok()?,
            strength: u8::try_from(take("Strength")?).ok()?,
            flags: u32::try_from(take("Flags")?).ok()?,
            wpa_flags: u32::try_from(take("WpaFlags")?).ok()?,
            rsn_flags: u32::try_from(take("RsnFlags")?).ok()?,
            path,
        })
    }

    /// Settings paths of the connections active on devices other than
    /// `iface`. Devices that vanish mid-read are skipped.
    async fn settings_active_elsewhere(
        conn: &Connection,
        iface: &str,
    ) -> zbus::Result<HashSet<String>> {
        let devs = devices(conn).await?;
        let reads = devs.iter().filter(|d| d.name != iface).map(|d| async move {
            let dev = proxy_at!(DeviceProxy, conn, d.path.clone()).await?;
            let ac_path = dev.active_connection().await?;
            if ac_path.as_str() == NO_OBJECT {
                return Ok(None);
            }
            let ac = proxy_at!(ActiveConnectionProxy, conn, ac_path).await?;
            let settings = ac.connection().await?;
            Ok::<_, zbus::Error>(
                (settings.as_str() != NO_OBJECT).then(|| settings.as_str().to_owned()),
            )
        });
        Ok(join_all(reads)
            .await
            .into_iter()
            .filter_map(|r| r.ok().flatten())
            .collect())
    }

    /// Marks the profiles in `active_elsewhere` (settings paths).
    fn mark_active_elsewhere(
        profiles: &[(OwnedObjectPath, ProfileInfo)],
        active_elsewhere: &HashSet<String>,
    ) -> Vec<ProfileInfo> {
        profiles
            .iter()
            .map(|(path, info)| ProfileInfo {
                active_elsewhere: active_elsewhere.contains(path.as_str()),
                ..info.clone()
            })
            .collect()
    }

    async fn saved_profiles(
        conn: &Connection,
    ) -> zbus::Result<Vec<(OwnedObjectPath, ProfileInfo)>> {
        let settings = proxy_at!(
            SettingsProxy,
            conn,
            "/org/freedesktop/NetworkManager/Settings"
        )
        .await?;
        let paths = settings.list_connections().await?;
        let reads = paths.into_iter().map(|path| async move {
            let c = proxy_at!(SettingsConnectionProxy, conn, path.clone()).await?;
            let s = c.get_settings().await?;
            Ok::<_, zbus::Error>((path, profile_info(s)))
        });
        Ok(join_all(reads).await.into_iter().flatten().collect())
    }

    fn profile_info(mut s: HashMap<String, HashMap<String, OwnedVariant>>) -> ProfileInfo {
        let mut take_str = |section: &str, key: &str| {
            s.get_mut(section)
                .and_then(|m| m.remove(key))
                .and_then(|v| String::try_from(v).ok())
        };
        let kind = take_str("connection", "type");
        let iface = take_str("connection", "interface-name");
        let mode = take_str(super::WIRELESS_TYPE, "mode");
        let ssid = s
            .get_mut(super::WIRELESS_TYPE)
            .and_then(|m| m.remove("ssid"))
            .and_then(|v| Vec::<u8>::try_from(v).ok());
        ProfileInfo {
            kind,
            iface,
            ssid,
            mode,
            active_elsewhere: false,
        }
    }

    impl WifiBackend for NmBackend {
        fn interfaces(&self) -> BoxFuture<'_, Result<Vec<Interface>>> {
            Box::pin(self.interfaces_impl())
        }

        fn scan<'a>(&'a self, iface: &'a str) -> BoxFuture<'a, Result<Vec<WifiNetwork>>> {
            Box::pin(self.scan_impl(iface))
        }

        fn active_connection<'a>(
            &'a self,
            iface: &'a str,
        ) -> BoxFuture<'a, Result<Option<ConnRef>>> {
            Box::pin(self.active_connection_impl(iface))
        }

        fn connect<'a>(
            &'a self,
            iface: &'a str,
            req: &'a ConnectRequest,
            timeout: Duration,
        ) -> BoxFuture<'a, std::result::Result<Connected, ConnectFailure>> {
            Box::pin(async move {
                let mut created = None;
                let result =
                    tokio::time::timeout(timeout, self.connect_impl(iface, req, &mut created))
                        .await
                        .unwrap_or(Err(ConnectErrorCode::Timeout));
                match result {
                    Ok(path) => Ok(Connected {
                        conn: ConnRef::new(path.as_str()),
                        created: created.is_some(),
                    }),
                    Err(code) => Err(ConnectFailure {
                        code,
                        created: created.map(|p| ConnRef::new(p.as_str())),
                    }),
                }
            })
        }

        fn activate<'a>(&'a self, iface: &'a str, conn: &'a ConnRef) -> BoxFuture<'a, Result<()>> {
            Box::pin(self.activate_impl(iface, conn))
        }

        fn delete<'a>(&'a self, conn: &'a ConnRef) -> BoxFuture<'a, Result<()>> {
            Box::pin(self.delete_impl(conn))
        }

        fn set_autoconnect<'a>(
            &'a self,
            iface: &'a str,
            enabled: bool,
        ) -> BoxFuture<'a, Result<()>> {
            Box::pin(self.set_autoconnect_impl(iface, enabled))
        }

        fn disconnect<'a>(&'a self, iface: &'a str) -> BoxFuture<'a, Result<()>> {
            Box::pin(self.disconnect_impl(iface))
        }
    }
}
